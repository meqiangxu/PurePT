import Foundation

/// Raw attachment candidate retrieved from an iOS/iPadOS Share Extension host app.
public enum MobileSharePayloadCandidate: Equatable, Sendable {
  /// Local `.torrent` or generic file URL provided by Files or Safari.
  case torrentFileURL(URL, cleanupTemporaryFile: Bool)
  /// In-memory `.torrent` bytes with an optional suggested filename.
  case torrentData(Data, suggestedName: String?)
  /// Shared URL (such as `magnet:`, `file://`, or an unsupported `https://` page URL).
  case url(URL)
  /// Shared plain text that may contain a `magnet:` URI.
  case text(String)
}

/// Collection of candidates and load errors extracted from an extension request.
public struct MobileShareLoadBatch: Equatable, Sendable {
  /// Loaded payload candidates in presentation order.
  public let candidates: [MobileSharePayloadCandidate]
  /// Redacted descriptions of attachments that failed to load from the host app.
  public let loadErrors: [String]

  /// Creates a share load batch.
  public init(candidates: [MobileSharePayloadCandidate], loadErrors: [String] = []) {
    self.candidates = candidates
    self.loadErrors = loadErrors
  }
}

/// Typed, redacted error describing why a shared payload could not be imported.
public enum MobileShareInputFailure: LocalizedError, Equatable, Sendable {
  /// No supported attachments or text were supplied.
  case empty
  /// Host shared a web URL (only the normalized hostname is preserved to avoid leaking passkeys).
  case unsupportedWebURL(host: String?)
  /// Shared `.torrent` file failed bencode or metadata validation.
  case invalidTorrentFile(String)
  /// Shared `magnet:` link was malformed or missing a supported infohash.
  case invalidMagnetURI(String)
  /// Shared `.torrent` attachment exceeded `maxBytes`.
  case fileTooLarge(maxBytes: Int)
  /// Attachment could not be read from the host app.
  case unreadableAttachment(String)

  /// Localized, redacted error description safe for UI alerts.
  public var errorDescription: String? {
    switch self {
    case .empty:
      return L10n.string(
        "No .torrent file or magnet link was found in this share. Open PurePT to add manually."
      )
    case .unsupportedWebURL(let host):
      if let host, !host.isEmpty {
        return L10n.format(
          "Web pages (%@) cannot be fetched automatically. Share a .torrent file or a magnet: "
            + "link instead.",
          SafetyRedactor.redactForLog(host)
        )
      }
      return L10n.string(
        "Web pages cannot be fetched automatically. Share a .torrent file or a magnet: link "
          + "instead."
      )
    case .invalidTorrentFile(let detail):
      return detail
    case .invalidMagnetURI(let detail):
      return detail
    case .fileTooLarge(let maxBytes):
      return L10n.format(
        "The shared .torrent file exceeds the maximum supported size (%@).",
        Formatters.compactBytes(Int64(max(0, maxBytes)))
      )
    case .unreadableAttachment(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string("The shared attachment could not be read. Try saving and importing it.")
      }
      return safe
    }
  }
}

/// Output of parsing and prioritizing raw Share Extension payloads.
public enum MobileShareExtractionResult: Equatable, Sendable {
  /// Validated import input paired with any owned temporary files to clean up on finish/cancel.
  case resolved(MobileImportInput, ownedTempFiles: [URL])
  /// No valid import source was found; all candidate temporary files have already been deleted.
  case unsupported(MobileShareInputFailure)
}

/// Extracts, validates, and redacts Share Extension attachments while cleaning temporary files.
public enum MobileShareInputExtractor: Sendable {
  /// Prioritizes `.torrent` files/data, then `magnet:` URLs, then embedded `magnet:` text.
  public static func extract(
    from batch: MobileShareLoadBatch,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) -> MobileShareExtractionResult {
    let safeMaxBytes = max(0, maxTorrentBytes)
    var candidateTempFiles: [URL] = []
    for candidate in batch.candidates {
      if case .torrentFileURL(let url, let cleanup) = candidate, cleanup {
        candidateTempFiles.append(url)
      }
    }

    var firstTorrentFailure: MobileShareInputFailure?
    var firstMagnetFailure: MobileShareInputFailure?
    var firstWebURLHost: String?
    var sawWebURL = false

    // 1. Prioritize .torrent files, in-memory .torrent data, and file:// URLs.
    for candidate in batch.candidates {
      switch candidate {
      case .torrentFileURL(let url, let cleanup):
        switch resolveFileURL(url, cleanup: cleanup, maxBytes: safeMaxBytes) {
        case .success(let selectedTempURL):
          let extras = candidateTempFiles.filter { $0 != selectedTempURL }
          MobileImportTempFileCleaner.removeTemporaryFiles(extras)
          let owned = selectedTempURL.map { [$0] } ?? []
          let targetURL = selectedTempURL ?? url
          return .resolved(
            .torrentFile(targetURL, cleanupTemporaryFile: false), ownedTempFiles: owned)
        case .failure(let failure):
          if firstTorrentFailure == nil {
            firstTorrentFailure = failure
          }
        }

      case .torrentData(let data, let suggestedName):
        guard data.count <= safeMaxBytes else {
          if firstTorrentFailure == nil {
            firstTorrentFailure = .fileTooLarge(maxBytes: safeMaxBytes)
          }
          continue
        }
        do {
          _ = try MobileTorrentImporter.parseInput(
            .torrentData(data, sourceName: suggestedName, temporaryFileURL: nil)
          )
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          return .resolved(
            .torrentData(data, sourceName: suggestedName, temporaryFileURL: nil),
            ownedTempFiles: []
          )
        } catch {
          if firstTorrentFailure == nil {
            firstTorrentFailure = .invalidTorrentFile(SafetyRedactor.redactError(error))
          }
        }

      case .url(let url):
        if url.isFileURL {
          switch resolveFileURL(url, cleanup: false, maxBytes: safeMaxBytes) {
          case .success(let selectedTempURL):
            let extras = candidateTempFiles.filter { $0 != selectedTempURL }
            MobileImportTempFileCleaner.removeTemporaryFiles(extras)
            let owned = selectedTempURL.map { [$0] } ?? []
            let targetURL = selectedTempURL ?? url
            return .resolved(
              .torrentFile(targetURL, cleanupTemporaryFile: false),
              ownedTempFiles: owned
            )
          case .failure(let failure):
            if firstTorrentFailure == nil {
              firstTorrentFailure = failure
            }
          }
        }

      case .text:
        continue
      }
    }

    // 2. Next inspect magnet: URLs (capturing only hostname for unsupported web URLs).
    for candidate in batch.candidates {
      guard case .url(let url) = candidate, !url.isFileURL else { continue }
      let raw = url.absoluteString
      if raw.lowercased().hasPrefix("magnet:") {
        do {
          _ = try MobileTorrentImporter.parseInput(.magnetURI(raw))
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          return .resolved(.magnetURI(raw), ownedTempFiles: [])
        } catch {
          if firstMagnetFailure == nil {
            firstMagnetFailure = .invalidMagnetURI(SafetyRedactor.redactError(error))
          }
        }
      } else {
        sawWebURL = true
        if firstWebURLHost == nil {
          firstWebURLHost = normalizedHostOnly(from: url)
        }
      }
    }

    // 3. Finally inspect plain text for exact or embedded magnet: URIs.
    for candidate in batch.candidates {
      guard case .text(let rawText) = candidate else { continue }
      if let magnet = extractMagnetURI(from: rawText) {
        do {
          _ = try MobileTorrentImporter.parseInput(.magnetURI(magnet))
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          return .resolved(.magnetURI(magnet), ownedTempFiles: [])
        } catch {
          if firstMagnetFailure == nil {
            firstMagnetFailure = .invalidMagnetURI(SafetyRedactor.redactError(error))
          }
        }
      } else if let webURL = extractEmbeddedWebURL(from: rawText) {
        sawWebURL = true
        if firstWebURLHost == nil {
          firstWebURLHost = normalizedHostOnly(from: webURL)
        }
      }
    }

    MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)

    if let firstTorrentFailure {
      return .unsupported(firstTorrentFailure)
    }
    if let firstMagnetFailure {
      return .unsupported(firstMagnetFailure)
    }
    if sawWebURL {
      return .unsupported(.unsupportedWebURL(host: firstWebURLHost))
    }
    if let loadError = batch.loadErrors.first {
      return .unsupported(.unreadableAttachment(SafetyRedactor.redactForLog(loadError)))
    }
    return .unsupported(.empty)
  }

  /// Extracts a normalized `magnet:` URI substring from arbitrary shared text, if present.
  public static func extractMagnetURI(from text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard let range = trimmed.range(of: "magnet:?", options: [.caseInsensitive]) else {
      return nil
    }
    let suffix = trimmed[range.lowerBound...]
    let stopChars = CharacterSet.whitespacesAndNewlines.union(
      CharacterSet(charactersIn: "\"<>`")
    )
    let end =
      suffix.unicodeScalars.firstIndex { stopChars.contains($0) } ?? suffix.endIndex
    var candidate = String(suffix[..<end])
    // An apostrophe, semicolon or parenthesis can be part of a tracker URL or display name.
    if let opening = trimmed[..<range.lowerBound].last,
      let closing = ["'": "'", "(": ")", "[": "]", "{": "}"][String(opening)],
      let delimiter = candidate.range(of: closing, options: .backwards),
      candidate[delimiter.upperBound...].allSatisfy({ $0.isPunctuation })
    {
      candidate.removeSubrange(delimiter.lowerBound...)
    }
    if MagnetLinkParser.parse(candidate) == nil {
      candidate = candidate.trimmingCharacters(in: CharacterSet(charactersIn: ".,;)]}"))
    }
    return candidate.lowercased().hasPrefix("magnet:?") ? candidate : nil
  }

  private static func extractEmbeddedWebURL(from text: String) -> URL? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      return nil
    }
    return url
  }

  private static func normalizedHostOnly(from url: URL) -> String? {
    guard
      let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !host.isEmpty
    else {
      return nil
    }
    return SafetyRedactor.redactForLog(host.lowercased())
  }

  private static func resolveFileURL(
    _ url: URL,
    cleanup: Bool,
    maxBytes: Int
  ) -> Result<URL?, MobileShareInputFailure> {
    guard url.isFileURL else {
      return .failure(
        .unreadableAttachment(L10n.string("Only local .torrent files are supported.")))
    }

    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }

    if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      fileSize > maxBytes
    {
      return .failure(.fileTooLarge(maxBytes: maxBytes))
    }

    do {
      _ = try MobileTorrentImporter.parseInput(.torrentFile(url, cleanupTemporaryFile: false))
      return .success(cleanup ? url : nil)
    } catch {
      return .failure(.invalidTorrentFile(SafetyRedactor.redactError(error)))
    }
  }
}
