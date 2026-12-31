import Foundation

/// Raw attachment candidate retrieved from an iOS/iPadOS Share Extension host app.
public enum MobileSharePayloadCandidate: Equatable, Sendable {
  /// Local `.torrent` or generic file URL provided by Files or Safari.
  case torrentFileURL(URL, cleanupTemporaryFile: Bool)
  /// In-memory `.torrent` bytes with an optional suggested filename.
  case torrentData(Data, suggestedName: String?)
  /// Pre-validated import metadata produced off the main actor without retaining raw bytes.
  case preparedTorrent(MobileImportPreparedSource)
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

/// Output of parsing and prioritizing raw Share Extension payloads into legacy inputs.
public enum MobileShareExtractionResult: Equatable, Sendable {
  /// Validated import input paired with any owned temporary files to clean up on finish/cancel.
  case resolved(MobileImportInput, ownedTempFiles: [URL])
  /// No valid import source was found; all candidate temporary files have already been deleted.
  case unsupported(MobileShareInputFailure)
}

/// Output of extracting and validating Share Extension payloads into reusable prepared metadata.
public enum MobileSharePreparedExtractionResult: Equatable, Sendable {
  /// Validated metadata paired with any owned temporary files to clean up on finish/cancel.
  case resolved(MobileImportPreparedSource, ownedTempFiles: [URL])
  /// No valid import source was found; all candidate temporary files have already been deleted.
  case unsupported(MobileShareInputFailure)
}

/// Extracts, validates, and redacts Share Extension attachments while cleaning temporary files.
public enum MobileShareInputExtractor: Sendable {
  typealias TorrentParser =
    @Sendable (MobileImportInput, Int) throws -> MobileImportPreparedSource

  private enum InternalExtractionOutcome {
    case resolved(
      prepared: MobileImportPreparedSource,
      legacyInput: MobileImportInput?,
      ownedTempFiles: [URL]
    )
    case unsupported(MobileShareInputFailure)
  }

  /// Prioritizes `.torrent` files/data, then `magnet:` URLs, then embedded `magnet:` text.
  public static func extract(
    from batch: MobileShareLoadBatch,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) -> MobileShareExtractionResult {
    let outcome = extractOutcome(
      from: batch,
      maxTorrentBytes: maxTorrentBytes,
      includeLegacyInput: true,
      parser: Self.defaultParse
    )
    switch outcome {
    case .unsupported(let failure):
      return .unsupported(failure)
    case .resolved(_, let legacyInput, let ownedTempFiles):
      guard let legacyInput else {
        MobileImportTempFileCleaner.removeTemporaryFiles(ownedTempFiles)
        return .unsupported(
          .unreadableAttachment(
            L10n.string("The shared attachment could not be read. Try saving and importing it.")
          )
        )
      }
      return .resolved(legacyInput, ownedTempFiles: ownedTempFiles)
    }
  }

  /// Extracts and validates once, returning reusable metadata with temporary file ownership split.
  public static func extractPrepared(
    from batch: MobileShareLoadBatch,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) -> MobileSharePreparedExtractionResult {
    extractPrepared(
      from: batch,
      maxTorrentBytes: maxTorrentBytes,
      parser: Self.defaultParse
    )
  }

  static func extractPrepared(
    from batch: MobileShareLoadBatch,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes,
    parser: TorrentParser
  ) -> MobileSharePreparedExtractionResult {
    let outcome = extractOutcome(
      from: batch,
      maxTorrentBytes: maxTorrentBytes,
      includeLegacyInput: false,
      parser: parser
    )
    switch outcome {
    case .unsupported(let failure):
      return .unsupported(failure)
    case .resolved(let prepared, _, let ownedTempFiles):
      return .resolved(prepared, ownedTempFiles: ownedTempFiles)
    }
  }

  static func defaultParse(
    _ input: MobileImportInput,
    maxBytes: Int
  ) throws -> MobileImportPreparedSource {
    try MobileTorrentImporter.parseInput(input, maxTorrentBytes: maxBytes)
  }

  private static func extractOutcome(
    from batch: MobileShareLoadBatch,
    maxTorrentBytes: Int,
    includeLegacyInput: Bool,
    parser: TorrentParser
  ) -> InternalExtractionOutcome {
    let safeMaxBytes = max(0, maxTorrentBytes)
    var candidateTempFiles: [URL] = []
    for candidate in batch.candidates {
      switch candidate {
      case .torrentFileURL(let url, let cleanup) where cleanup:
        candidateTempFiles.append(url)
      case .preparedTorrent(let prepared):
        candidateTempFiles.append(contentsOf: prepared.temporaryFileURLs)
      default:
        break
      }
    }

    var firstTorrentFailure: MobileShareInputFailure?
    var firstMagnetFailure: MobileShareInputFailure?
    var firstWebURLHost: String?
    var sawWebURL = false

    // 1. Prioritize pre-validated torrents, .torrent files/data, and file:// URLs.
    for candidate in batch.candidates {
      if Task.isCancelled {
        MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
        return .unsupported(.empty)
      }
      switch candidate {
      case .preparedTorrent(let prepared):
        guard prepared.metadata != nil else { continue }
        switch validatePreparedCandidate(prepared, maxBytes: safeMaxBytes) {
        case .success(let validated):
          let owned = prepared.temporaryFileURLs
          let ownedSet = Set(owned)
          let extras = candidateTempFiles.filter { !ownedSet.contains($0) }
          MobileImportTempFileCleaner.removeTemporaryFiles(extras)
          let legacyInput = includeLegacyInput ? legacyInputFromPrepared(validated) : nil
          return .resolved(
            prepared: stripTemporaryFiles(from: validated),
            legacyInput: legacyInput,
            ownedTempFiles: owned
          )
        case .failure(let failure):
          if firstTorrentFailure == nil {
            firstTorrentFailure = failure
          }
        }

      case .torrentFileURL(let url, let cleanup):
        switch resolveFileURL(url, cleanup: cleanup, maxBytes: safeMaxBytes, parser: parser) {
        case .success(let resolved):
          let extras = candidateTempFiles.filter { $0 != resolved.ownedTempURL }
          MobileImportTempFileCleaner.removeTemporaryFiles(extras)
          let owned = resolved.ownedTempURL.map { [$0] } ?? []
          let targetURL = resolved.ownedTempURL ?? url
          let legacyInput: MobileImportInput? =
            includeLegacyInput ? .torrentFile(targetURL, cleanupTemporaryFile: false) : nil
          return .resolved(
            prepared: stripTemporaryFiles(from: resolved.prepared),
            legacyInput: legacyInput,
            ownedTempFiles: owned
          )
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
          let prepared = try parser(
            .torrentData(data, sourceName: suggestedName, temporaryFileURL: nil),
            safeMaxBytes
          )
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          let legacyInput: MobileImportInput? =
            includeLegacyInput
            ? .torrentData(data, sourceName: suggestedName, temporaryFileURL: nil) : nil
          return .resolved(
            prepared: stripTemporaryFiles(from: prepared),
            legacyInput: legacyInput,
            ownedTempFiles: []
          )
        } catch {
          if firstTorrentFailure == nil {
            firstTorrentFailure = mapTorrentParseFailure(error, maxBytes: safeMaxBytes)
          }
        }

      case .url(let url):
        if url.isFileURL {
          switch resolveFileURL(url, cleanup: false, maxBytes: safeMaxBytes, parser: parser) {
          case .success(let resolved):
            let extras = candidateTempFiles.filter { $0 != resolved.ownedTempURL }
            MobileImportTempFileCleaner.removeTemporaryFiles(extras)
            let owned = resolved.ownedTempURL.map { [$0] } ?? []
            let targetURL = resolved.ownedTempURL ?? url
            let legacyInput: MobileImportInput? =
              includeLegacyInput ? .torrentFile(targetURL, cleanupTemporaryFile: false) : nil
            return .resolved(
              prepared: stripTemporaryFiles(from: resolved.prepared),
              legacyInput: legacyInput,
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

    // 2. Next inspect magnet: URLs and magnet-backed prepared sources.
    for candidate in batch.candidates {
      if Task.isCancelled {
        MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
        return .unsupported(.empty)
      }
      if case .preparedTorrent(let prepared) = candidate, prepared.metadata == nil {
        switch validatePreparedCandidate(prepared, maxBytes: safeMaxBytes) {
        case .success(let validated):
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          let legacyInput = includeLegacyInput ? legacyInputFromPrepared(validated) : nil
          return .resolved(
            prepared: stripTemporaryFiles(from: validated),
            legacyInput: legacyInput,
            ownedTempFiles: []
          )
        case .failure(let failure):
          if firstMagnetFailure == nil {
            firstMagnetFailure = failure
          }
        }
        continue
      }
      guard case .url(let url) = candidate, !url.isFileURL else { continue }
      let raw = url.absoluteString
      if raw.lowercased().hasPrefix("magnet:") {
        do {
          let prepared = try parser(.magnetURI(raw), safeMaxBytes)
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          return .resolved(
            prepared: stripTemporaryFiles(from: prepared),
            legacyInput: includeLegacyInput ? .magnetURI(raw) : nil,
            ownedTempFiles: []
          )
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
      if Task.isCancelled {
        MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
        return .unsupported(.empty)
      }
      guard case .text(let rawText) = candidate else { continue }
      if let magnet = extractMagnetURI(from: rawText) {
        do {
          let prepared = try parser(.magnetURI(magnet), safeMaxBytes)
          MobileImportTempFileCleaner.removeTemporaryFiles(candidateTempFiles)
          return .resolved(
            prepared: stripTemporaryFiles(from: prepared),
            legacyInput: includeLegacyInput ? .magnetURI(magnet) : nil,
            ownedTempFiles: []
          )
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

  private static func validatePreparedCandidate(
    _ prepared: MobileImportPreparedSource,
    maxBytes: Int
  ) -> Result<MobileImportPreparedSource, MobileShareInputFailure> {
    if let metadata = prepared.metadata {
      guard metadata.torrentFileBytes >= 0, metadata.torrentFileBytes <= Int64(maxBytes) else {
        return .failure(.fileTooLarge(maxBytes: maxBytes))
      }
    }
    do {
      try MobileTorrentImporter.validatePreparedSource(prepared)
      return .success(prepared)
    } catch {
      if prepared.metadata != nil {
        return .failure(.invalidTorrentFile(SafetyRedactor.redactError(error)))
      }
      return .failure(.invalidMagnetURI(SafetyRedactor.redactError(error)))
    }
  }

  private static func stripTemporaryFiles(
    from prepared: MobileImportPreparedSource
  ) -> MobileImportPreparedSource {
    guard !prepared.temporaryFileURLs.isEmpty else { return prepared }
    return MobileImportPreparedSource(
      source: prepared.source,
      metadata: prepared.metadata,
      magnetURI: prepared.magnetURI,
      infoHash: prepared.infoHash,
      displayName: prepared.displayName,
      temporaryFileURLs: [],
      supportsFileSelection: prepared.supportsFileSelection,
      supportsFilePriorities: prepared.supportsFilePriorities,
      magnetPendingMetadataNotice: prepared.magnetPendingMetadataNotice,
      paddingExcludedCount: prepared.paddingExcludedCount
    )
  }

  private static func legacyInputFromPrepared(
    _ prepared: MobileImportPreparedSource
  ) -> MobileImportInput? {
    if let magnetURI = prepared.magnetURI {
      return .magnetURI(magnetURI)
    }
    guard let metadata = prepared.metadata else { return nil }
    if let data = Data(base64Encoded: metadata.metainfoBase64), !data.isEmpty {
      return .torrentData(
        data,
        sourceName: metadata.sourceURL?.lastPathComponent,
        temporaryFileURL: nil
      )
    }
    if let sourceURL = metadata.sourceURL, sourceURL.isFileURL {
      return .torrentFile(sourceURL, cleanupTemporaryFile: false)
    }
    return nil
  }

  private static func mapTorrentParseFailure(
    _ error: Error,
    maxBytes: Int
  ) -> MobileShareInputFailure {
    let tooLargeMessage = SafetyRedactor.redactError(
      TorrentFileParser.ParseError.fileTooLarge(maxBytes: maxBytes)
    )
    if let validation = error as? MobileImportValidationError,
      case .invalidTorrentFile(let detail) = validation,
      detail == tooLargeMessage
    {
      return .fileTooLarge(maxBytes: maxBytes)
    }
    return .invalidTorrentFile(SafetyRedactor.redactError(error))
  }

  private struct ResolvedFileCandidate {
    let prepared: MobileImportPreparedSource
    let ownedTempURL: URL?
  }

  private static func resolveFileURL(
    _ url: URL,
    cleanup: Bool,
    maxBytes: Int,
    parser: TorrentParser
  ) -> Result<ResolvedFileCandidate, MobileShareInputFailure> {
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
      let prepared = try parser(.torrentFile(url, cleanupTemporaryFile: false), maxBytes)
      return .success(ResolvedFileCandidate(prepared: prepared, ownedTempURL: cleanup ? url : nil))
    } catch {
      return .failure(mapTorrentParseFailure(error, maxBytes: maxBytes))
    }
  }
}
