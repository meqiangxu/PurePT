import Foundation

/// Origin category for a suggested daemon download directory.
public enum DownloadDirectorySource: String, Codable, Equatable, Hashable, Sendable {
  /// The daemon's configured default download directory.
  case daemonDefault
  /// A directory explicitly saved in the server profile's presets.
  case savedPreset
  /// A directory discovered automatically from existing torrents on the daemon.
  case discovered
}

/// Aggregated torrent usage statistics for a normalized download directory.
public struct DiscoveredDownloadDirectory: Identifiable, Equatable, Hashable, Sendable {
  /// Normalized download directory path.
  public let path: String
  /// Number of torrents currently using this directory.
  public let torrentCount: Int
  /// Most recent `addedDate` timestamp observed among torrents in this directory.
  public let latestAddedDate: TimeInterval

  /// Stable identifier matching the normalized `path`.
  public var id: String { path }

  /// Creates a `DiscoveredDownloadDirectory` summary.
  public init(path: String, torrentCount: Int, latestAddedDate: TimeInterval) {
    self.path = path
    self.torrentCount = torrentCount
    self.latestAddedDate = latestAddedDate
  }
}

/// A deduplicated download directory suggestion for add/move/settings pickers.
public struct DownloadDirectorySuggestion: Identifiable, Equatable, Hashable, Sendable {
  /// Normalized download directory path.
  public let path: String
  /// Highest-precedence source for this directory.
  public let source: DownloadDirectorySource
  /// Number of torrents currently using this directory.
  public let torrentCount: Int
  /// Most recent `addedDate` timestamp observed among torrents in this directory.
  public let latestAddedDate: TimeInterval

  /// Stable identifier matching the normalized `path`.
  public var id: String { path }

  /// Creates a `DownloadDirectorySuggestion`.
  public init(
    path: String,
    source: DownloadDirectorySource,
    torrentCount: Int = 0,
    latestAddedDate: TimeInterval = 0
  ) {
    self.path = path
    self.source = source
    self.torrentCount = torrentCount
    self.latestAddedDate = latestAddedDate
  }
}

/// Pure helpers for normalizing, discovering, deduplicating, labeling, and filtering server paths.
public enum DownloadDirectoryCatalog: Sendable {
  /// Normalizes a daemon directory path, returning `nil` for empty or control-character input.
  public static func normalizePath(_ raw: String) -> String? {
    guard !raw.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) else {
      return nil
    }
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    while trimmed.count > 1 {
      guard let last = trimmed.last, last == "/" || last == "\\" else {
        break
      }
      if isWindowsDriveRoot(trimmed) {
        break
      }
      trimmed.removeLast()
    }
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Sorts aggregated directory statistics deterministically by count, recency, and path.
  public static func sortedDiscoveredDirectories(
    from statsByPath: [String: (count: Int, latestAddedDate: TimeInterval)]
  ) -> [DiscoveredDownloadDirectory] {
    statsByPath.map { path, stats in
      DiscoveredDownloadDirectory(
        path: path,
        torrentCount: stats.count,
        latestAddedDate: stats.latestAddedDate.isFinite ? stats.latestAddedDate : 0
      )
    }
    .sorted(by: compareDiscoveredDirectories)
  }

  /// Aggregates and sorts unique normalized download directories from `torrents`.
  public static func discoverDirectories(
    from torrents: [Torrent]
  ) -> [DiscoveredDownloadDirectory] {
    var statsByPath: [String: (count: Int, latestAddedDate: TimeInterval)] = [:]
    for torrent in torrents {
      guard let path = normalizePath(torrent.downloadDir) else { continue }
      let addedDate = torrent.addedDate.isFinite ? torrent.addedDate : 0
      if var existing = statsByPath[path] {
        existing.count += 1
        existing.latestAddedDate = max(existing.latestAddedDate, addedDate)
        statsByPath[path] = existing
      } else {
        statsByPath[path] = (count: 1, latestAddedDate: addedDate)
      }
    }
    return sortedDiscoveredDirectories(from: statsByPath)
  }

  /// Merges default, preset, and discovered paths with precedence
  /// `daemonDefault > savedPreset > discovered`.
  public static func buildSuggestions(
    sessionDownloadDir: String?,
    savedPresets: [String],
    discovered: [DiscoveredDownloadDirectory]
  ) -> [DownloadDirectorySuggestion] {
    var discoveredByPath: [String: (count: Int, latestAddedDate: TimeInterval)] = [:]
    for entry in discovered {
      guard let path = normalizePath(entry.path) else { continue }
      let addedDate = entry.latestAddedDate.isFinite ? entry.latestAddedDate : 0
      if var existing = discoveredByPath[path] {
        existing.count += max(0, entry.torrentCount)
        existing.latestAddedDate = max(existing.latestAddedDate, addedDate)
        discoveredByPath[path] = existing
      } else {
        discoveredByPath[path] = (count: max(0, entry.torrentCount), latestAddedDate: addedDate)
      }
    }

    var suggestions: [DownloadDirectorySuggestion] = []
    var seen = Set<String>()

    if let rawDefault = sessionDownloadDir,
      let defaultPath = normalizePath(rawDefault),
      seen.insert(defaultPath).inserted
    {
      let stats = discoveredByPath[defaultPath]
      suggestions.append(
        DownloadDirectorySuggestion(
          path: defaultPath,
          source: .daemonDefault,
          torrentCount: stats?.count ?? 0,
          latestAddedDate: stats?.latestAddedDate ?? 0
        )
      )
    }

    for rawPreset in savedPresets {
      guard let presetPath = normalizePath(rawPreset),
        seen.insert(presetPath).inserted
      else {
        continue
      }
      let stats = discoveredByPath[presetPath]
      suggestions.append(
        DownloadDirectorySuggestion(
          path: presetPath,
          source: .savedPreset,
          torrentCount: stats?.count ?? 0,
          latestAddedDate: stats?.latestAddedDate ?? 0
        )
      )
    }

    let sortedDiscovered = sortedDiscoveredDirectories(from: discoveredByPath)
    for entry in sortedDiscovered where seen.insert(entry.path).inserted {
      suggestions.append(
        DownloadDirectorySuggestion(
          path: entry.path,
          source: .discovered,
          torrentCount: entry.torrentCount,
          latestAddedDate: entry.latestAddedDate
        )
      )
    }

    return suggestions
  }

  /// Convenience overload that discovers directories directly from `torrents`.
  public static func buildSuggestions(
    sessionDownloadDir: String?,
    savedPresets: [String],
    torrents: [Torrent]
  ) -> [DownloadDirectorySuggestion] {
    buildSuggestions(
      sessionDownloadDir: sessionDownloadDir,
      savedPresets: savedPresets,
      discovered: discoverDirectories(from: torrents)
    )
  }

  /// Returns `true` when `rawPath` matches the daemon default or any saved preset.
  public static func isSavedPresetOrDefault(
    _ rawPath: String,
    sessionDownloadDir: String?,
    savedPresets: [String]
  ) -> Bool {
    guard let normalized = normalizePath(rawPath) else { return false }
    if let sessionDownloadDir, normalizePath(sessionDownloadDir) == normalized {
      return true
    }
    return savedPresets.contains { normalizePath($0) == normalized }
  }

  /// Computes compact display labels (last 2 components by default), expanding on collisions.
  public static func shortDisplayLabels(for paths: [String]) -> [String: String] {
    var uniquePaths: [String] = []
    var seen = Set<String>()
    for path in paths where seen.insert(path).inserted {
      uniquePaths.append(path)
    }

    struct PathMeta {
      let path: String
      let components: [String]
      let separator: String
      var depth: Int

      var label: String {
        if components.isEmpty {
          return path
        }
        return components.suffix(depth).joined(separator: separator)
      }
    }

    var metas = uniquePaths.map { path -> PathMeta in
      let components =
        path
        .split { $0 == "/" || $0 == "\\" }
        .map(String.init)
      let separator = (path.contains("\\") && !path.contains("/")) ? "\\" : "/"
      return PathMeta(
        path: path,
        components: components,
        separator: separator,
        depth: min(2, components.count)
      )
    }

    var progressed = true
    while progressed {
      progressed = false
      var indicesByLabel: [String: [Int]] = [:]
      for (index, meta) in metas.enumerated() {
        indicesByLabel[meta.label, default: []].append(index)
      }

      for indices in indicesByLabel.values where indices.count > 1 {
        for index in indices where metas[index].depth < metas[index].components.count {
          metas[index].depth += 1
          progressed = true
        }
      }
    }

    var finalIndicesByLabel: [String: [Int]] = [:]
    for (index, meta) in metas.enumerated() {
      finalIndicesByLabel[meta.label, default: []].append(index)
    }

    var labels: [String: String] = [:]
    for meta in metas {
      let candidate = meta.label
      if (finalIndicesByLabel[candidate]?.count ?? 0) > 1 {
        labels[meta.path] = meta.path
      } else {
        labels[meta.path] = candidate
      }
    }
    return labels
  }

  /// Returns a disambiguated short display label for `path` relative to `allPaths`.
  public static func shortDisplayLabel(for path: String, among allPaths: [String] = []) -> String {
    let paths = allPaths.contains(path) ? allPaths : allPaths + [path]
    return shortDisplayLabels(for: paths)[path] ?? path
  }

  /// Filters and ranks `suggestions` for `rawQuery` while keeping all items for empty/exact input.
  public static func filteredSuggestions(
    _ suggestions: [DownloadDirectorySuggestion],
    matchingQuery rawQuery: String
  ) -> [DownloadDirectorySuggestion] {
    let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return suggestions }

    if let normalizedQuery = normalizePath(trimmed),
      suggestions.contains(where: { $0.path == normalizedQuery })
    {
      return suggestions
    }

    let loweredQuery = trimmed.lowercased()
    var lastComponentMatches: [DownloadDirectorySuggestion] = []
    var prefixMatches: [DownloadDirectorySuggestion] = []
    var otherMatches: [DownloadDirectorySuggestion] = []

    for suggestion in suggestions {
      guard suggestion.path.localizedCaseInsensitiveContains(trimmed) else {
        continue
      }
      let lastComponent =
        suggestion.path
        .split { $0 == "/" || $0 == "\\" }
        .last
        .map(String.init)
        ?? suggestion.path
      if lastComponent.localizedCaseInsensitiveContains(trimmed) {
        lastComponentMatches.append(suggestion)
      } else if suggestion.path.lowercased().hasPrefix(loweredQuery) {
        prefixMatches.append(suggestion)
      } else {
        otherMatches.append(suggestion)
      }
    }

    return lastComponentMatches + prefixMatches + otherMatches
  }

  private static func compareDiscoveredDirectories(
    _ lhs: DiscoveredDownloadDirectory,
    _ rhs: DiscoveredDownloadDirectory
  ) -> Bool {
    if lhs.torrentCount != rhs.torrentCount {
      return lhs.torrentCount > rhs.torrentCount
    }
    if lhs.latestAddedDate != rhs.latestAddedDate {
      return lhs.latestAddedDate > rhs.latestAddedDate
    }
    let ordered = lhs.path.localizedStandardCompare(rhs.path)
    if ordered != .orderedSame {
      return ordered == .orderedAscending
    }
    return lhs.path < rhs.path
  }

  private static func isWindowsDriveRoot(_ path: String) -> Bool {
    guard path.count == 3 else { return false }
    let chars = Array(path)
    guard let first = chars.first, first.isASCII && first.isLetter else {
      return false
    }
    return chars[1] == ":" && (chars[2] == "\\" || chars[2] == "/")
  }
}
