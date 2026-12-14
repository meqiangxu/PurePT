import Foundation

/// Pure validation and path-normalization policy for moving torrent data directories.
public enum MoveDataPolicy: Sendable {
  /// Trims surrounding whitespace and trailing directory separators from a path.
  public static func normalizedPath(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.count > 1 && trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed
  }

  /// Returns true when every torrent is already located at `destinationPath`.
  public static func isUnchangedDestination(
    _ destinationPath: String,
    currentDownloadDirs: [String]
  ) -> Bool {
    let normalizedDestination = normalizedPath(destinationPath)
    guard !currentDownloadDirs.isEmpty, !normalizedDestination.isEmpty else {
      return false
    }
    return currentDownloadDirs.allSatisfy { normalizedPath($0) == normalizedDestination }
  }

  /// Returns true when moving to `destinationPath` is valid and changes at least one directory.
  public static func canSubmit(destinationPath: String, currentDownloadDirs: [String]) -> Bool {
    let normalizedDestination = normalizedPath(destinationPath)
    guard !currentDownloadDirs.isEmpty, !normalizedDestination.isEmpty else {
      return false
    }
    return !isUnchangedDestination(destinationPath, currentDownloadDirs: currentDownloadDirs)
  }

  /// Computes the saturated total byte size across the given torrents.
  public static func totalDataBytes(for torrents: [Torrent]) -> Int64 {
    torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.effectiveTotalBytes)) }
  }
}
