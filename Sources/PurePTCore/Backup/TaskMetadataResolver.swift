import CryptoKit
import Foundation

/// Options bounding memory, item size, and concurrency during original metadata discovery.
public struct TaskMetadataResolutionOptions: Sendable {
  /// Maximum permitted byte size for a single candidate torrent file.
  public let maxItemBytes: Int
  /// Maximum aggregate bytes retained in memory across all discovered candidates.
  public let maxTotalBytes: Int
  /// Maximum concurrent backend export requests.
  public let maxConcurrentReads: Int

  /// Creates bounded discovery options.
  public init(
    maxItemBytes: Int = TorrentFileParser.maxTorrentFileBytes,
    maxTotalBytes: Int = 256 * 1024 * 1024,
    maxConcurrentReads: Int = 4
  ) {
    self.maxItemBytes = max(1, maxItemBytes)
    self.maxTotalBytes = max(self.maxItemBytes, maxTotalBytes)
    self.maxConcurrentReads = max(1, maxConcurrentReads)
  }
}

/// Validated candidate torrent file held strictly in memory during resolution.
public struct ValidatedTorrentCandidate: Equatable, Sendable {
  /// Lowercase 40-character SHA-1 infohash when present.
  public let infoHashV1: String?
  /// Lowercase 64-character SHA-256 infohash when present.
  public let infoHashV2: String?
  /// SHA-256 hex digest of the raw original torrent bytes.
  public let rawSHA256: String
  /// Suggested basename for manual recovery; never trusted as a path.
  public let suggestedFilename: String
  /// Whether the BitTorrent private flag is set.
  public let isPrivate: Bool
  /// Normalized deduplicated tracker hosts extracted from announce tiers.
  public let sanitizedTrackerHosts: [String]
  /// SHA-256 hex fingerprint of normalized announce tiers without storing plaintext URLs.
  public let announceSetFingerprint: String?
  /// Provenance describing where this candidate was read from.
  public let provenance: TaskMetadataProvenance
  /// Exact original torrent bytes preserved unmodified.
  public let rawData: Data

  /// Returns all canonical identities represented by this candidate.
  public var canonicalIdentities: [String] {
    var ids: [String] = []
    if let v1 = infoHashV1 { ids.append(v1) }
    if let v2 = infoHashV2 { ids.append(v2) }
    return ids
  }
}

/// Read-only single-pass index of validated original files discovered across metadata folders.
public struct TaskMetadataFolderIndex: Sendable {
  /// Validated candidates grouped by canonical v1 or v2 infohash.
  public let candidatesByIdentity: [String: [ValidatedTorrentCandidate]]
  /// Explicit metadata roots that were missing, unmounted, or unreadable.
  public let unavailableRoots: [String]
  /// Number of readable metadata roots scanned.
  public let scannedRootCount: Int
  /// Total number of duplicate byte-identical files collapsed during indexing.
  public let duplicateFileCount: Int
  /// Number of unreadable files encountered during scanning.
  public let readFailureCount: Int
  /// Number of corrupt or invalid torrent files skipped without hiding siblings.
  public let corruptFileCount: Int
  /// Number of resume-only records encountered without matching torrent metadata.
  public let resumeOnlyCount: Int
  /// Number of unrelated non-torrent files ignored.
  public let unrelatedFileCount: Int
  /// Number of distinct valid original files retained in memory.
  public let uniqueValidCount: Int
  /// True when at least one requested root was unavailable.
  public var hasUnavailableCoverage: Bool {
    !unavailableRoots.isEmpty
  }

  /// Creates an indexed folder scan snapshot.
  public init(
    candidatesByIdentity: [String: [ValidatedTorrentCandidate]],
    unavailableRoots: [String],
    scannedRootCount: Int,
    duplicateFileCount: Int,
    readFailureCount: Int,
    corruptFileCount: Int,
    resumeOnlyCount: Int,
    unrelatedFileCount: Int,
    uniqueValidCount: Int
  ) {
    self.candidatesByIdentity = candidatesByIdentity
    self.unavailableRoots = unavailableRoots
    self.scannedRootCount = scannedRootCount
    self.duplicateFileCount = duplicateFileCount
    self.readFailureCount = readFailureCount
    self.corruptFileCount = corruptFileCount
    self.resumeOnlyCount = resumeOnlyCount
    self.unrelatedFileCount = unrelatedFileCount
    self.uniqueValidCount = uniqueValidCount
  }

  /// Counts how many expected canonical task identities have at least one indexed candidate.
  public func matchedCount(for expectedTaskIDs: [String]) -> Int {
    expectedTaskIDs.reduce(0) { count, taskID in
      let normalized = TorrentID.normalize(taskID)
      let matches = candidatesByIdentity[normalized] ?? []
      return count + (matches.isEmpty ? 0 : 1)
    }
  }
}

/// Thread-safe counter box used to record directory enumerator errors.
private final class ErrorCounterBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func increment() {
    lock.lock()
    value += 1
    lock.unlock()
  }

  func current() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}

/// Read-only scanner and validator for original torrent metadata files.
public enum TaskMetadataFolderScanner: Sendable {
  private static let resumeExtensions: Set<String> = ["fastresume", "resume"]

  /// Scans explicit metadata folders in one read-only pass without modifying any files.
  public static func scan(
    metadataRoots: [URL],
    options: TaskMetadataResolutionOptions = TaskMetadataResolutionOptions(),
    fileManager: FileManager = .default
  ) throws -> TaskMetadataFolderIndex {
    var candidatesByIdentity: [String: [ValidatedTorrentCandidate]] = [:]
    var seenDigests = Set<String>()
    var unavailableRoots: [String] = []
    var scannedRootCount = 0
    var duplicateFileCount = 0
    let errorCounter = ErrorCounterBox()
    var corruptFileCount = 0
    var resumeOnlyCount = 0
    var unrelatedFileCount = 0
    var uniqueValidCount = 0
    var totalRetainedBytes = 0

    for root in metadataRoots {
      try Task.checkCancellation()
      let standardized = root.standardizedFileURL
      let resolvedRootPath = standardized.resolvingSymlinksInPath().path
      var isDirectory: ObjCBool = false
      guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
        isDirectory.boolValue
      else {
        unavailableRoots.append(
          SensitiveTextRedactor.redactSensitiveText(standardized.lastPathComponent)
        )
        continue
      }

      let rootErrorCounter = ErrorCounterBox()
      guard
        let enumerator = fileManager.enumerator(
          at: standardized,
          includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
          options: [.skipsHiddenFiles],
          errorHandler: { failingURL, _ in
            errorCounter.increment()
            let failingPath = failingURL.resolvingSymlinksInPath().standardizedFileURL.path
            if failingPath == resolvedRootPath {
              rootErrorCounter.increment()
            }
            return true
          }
        )
      else {
        unavailableRoots.append(
          SensitiveTextRedactor.redactSensitiveText(standardized.lastPathComponent)
        )
        continue
      }

      while let nextObject = enumerator.nextObject() {
        try Task.checkCancellation()
        guard let fileURL = nextObject as? URL else { continue }
        let ext = fileURL.pathExtension.lowercased()
        let resourceValues: URLResourceValues
        do {
          resourceValues = try fileURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
          )
        } catch {
          errorCounter.increment()
          continue
        }
        if resourceValues.isSymbolicLink == true {
          continue
        }
        guard resourceValues.isRegularFile == true else { continue }

        if resumeExtensions.contains(ext) {
          resumeOnlyCount += 1
          continue
        }
        guard ext == "torrent" else {
          unrelatedFileCount += 1
          continue
        }

        if let fileSize = resourceValues.fileSize, fileSize > options.maxItemBytes {
          corruptFileCount += 1
          continue
        }

        let data: Data
        do {
          let handle = try FileHandle(forReadingFrom: fileURL)
          defer { try? handle.close() }
          let readLimit = options.maxItemBytes < Int.max ? options.maxItemBytes + 1 : Int.max
          data = try handle.read(upToCount: readLimit) ?? Data()
        } catch {
          errorCounter.increment()
          continue
        }

        guard data.count <= options.maxItemBytes else {
          corruptFileCount += 1
          continue
        }

        guard
          let candidate = try? TaskMetadataValidator.validateCandidate(
            data: data,
            suggestedFilename: fileURL.lastPathComponent,
            provenance: .approvedMetadataFolder,
            maxBytes: options.maxItemBytes
          )
        else {
          corruptFileCount += 1
          continue
        }

        if seenDigests.contains(candidate.rawSHA256) {
          duplicateFileCount += 1
          continue
        }
        guard totalRetainedBytes <= options.maxTotalBytes,
          data.count <= options.maxTotalBytes - totalRetainedBytes
        else {
          throw TaskArchiveError.validationFailed(
            "Total in-memory metadata size exceeded the configured safety limit."
          )
        }
        seenDigests.insert(candidate.rawSHA256)
        totalRetainedBytes += data.count
        uniqueValidCount += 1

        for identity in candidate.canonicalIdentities {
          var list = candidatesByIdentity[identity] ?? []
          if !list.contains(where: { $0.rawSHA256 == candidate.rawSHA256 }) {
            list.append(candidate)
            candidatesByIdentity[identity] = list
          }
        }
      }

      if rootErrorCounter.current() > 0 {
        unavailableRoots.append(
          SensitiveTextRedactor.redactSensitiveText(standardized.lastPathComponent)
        )
      } else {
        scannedRootCount += 1
      }
    }

    return TaskMetadataFolderIndex(
      candidatesByIdentity: candidatesByIdentity,
      unavailableRoots: unavailableRoots,
      scannedRootCount: scannedRootCount,
      duplicateFileCount: duplicateFileCount,
      readFailureCount: errorCounter.current(),
      corruptFileCount: corruptFileCount,
      resumeOnlyCount: resumeOnlyCount,
      unrelatedFileCount: unrelatedFileCount,
      uniqueValidCount: uniqueValidCount
    )
  }
}

/// Pure validation helpers for torrent bencode bytes, infohashes, and tracker evidence.
public enum TaskMetadataValidator: Sendable {
  /// Validates raw torrent bytes and returns an in-memory candidate without mutating bytes.
  public static func validateCandidate(
    data: Data,
    suggestedFilename: String,
    provenance: TaskMetadataProvenance,
    maxBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) throws -> ValidatedTorrentCandidate {
    guard !data.isEmpty, data.count <= maxBytes else {
      throw TaskArchiveError.validationFailed("Candidate torrent file is empty or too large.")
    }
    guard data.first == UInt8(ascii: "d") else {
      throw TaskArchiveError.validationFailed("Candidate bytes do not start with a bencode dict.")
    }

    // Strict single-pass structural check for EOF, ASCII-digit lengths, announce tiers,
    // and BEP 52 piece layers before computing infohashes.
    let announceMetadata = try inspectRootAndExtractAnnounceTiers(from: data)

    let metadata: TorrentFileMetadata
    do {
      metadata = try TorrentFileParser.parse(
        data: data,
        sourceURL: nil,
        maxBytes: maxBytes,
        requirePayload: true
      )
    } catch {
      throw TaskArchiveError.validationFailed("Candidate is not a valid supported torrent file.")
    }
    guard metadata.hasKnownFileLayout else {
      throw TaskArchiveError.validationFailed("Candidate has an unsupported torrent file layout.")
    }

    let infoHashV1: String?
    let infoHashV2: String?
    guard let primary = metadata.infoHash else {
      throw TaskArchiveError.validationFailed("Candidate is missing a canonical infohash.")
    }
    let normalized = TorrentID.normalize(primary)
    if normalized.count == 40 {
      infoHashV1 = normalized
      infoHashV2 = metadata.hybridInfoHashV2.map(TorrentID.normalize)
    } else if normalized.count == 64 {
      infoHashV1 = nil
      infoHashV2 = normalized
    } else {
      throw TaskArchiveError.validationFailed("Candidate infohash length is unsupported.")
    }

    let fingerprint = computeAnnounceSetFingerprint(
      tiers: announceMetadata.tiers,
      unlistedLegacyAnnounce: announceMetadata.unlistedLegacyAnnounce
    )
    let safeName = sanitizeFilename(
      suggestedFilename,
      fallbackStem: infoHashV1 ?? infoHashV2 ?? "torrent"
    )
    return ValidatedTorrentCandidate(
      infoHashV1: infoHashV1,
      infoHashV2: infoHashV2,
      rawSHA256: sha256Hex(data),
      suggestedFilename: safeName,
      isPrivate: metadata.isPrivate,
      sanitizedTrackerHosts: Array(Set(metadata.trackerHosts.map { $0.lowercased() })).sorted(),
      announceSetFingerprint: fingerprint,
      provenance: provenance,
      rawData: data
    )
  }

  /// Computes a SHA-256 hex fingerprint over normalized announce URLs as a single tier.
  public static func computeAnnounceSetFingerprint(urls: [String]) -> String? {
    computeAnnounceSetFingerprint(tiers: [urls])
  }

  /// Computes a SHA-256 hex fingerprint preserving announce tier order and grouping.
  public static func computeAnnounceSetFingerprint(tiers: [[String]]) -> String? {
    computeAnnounceSetFingerprint(tiers: tiers, unlistedLegacyAnnounce: nil)
  }

  private static func computeAnnounceSetFingerprint(
    tiers: [[String]],
    unlistedLegacyAnnounce: String?
  ) -> String? {
    let normalizedTiers: [[String]] = tiers.compactMap { tier in
      let normalized = Array(
        Set(
          tier.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        )
      ).sorted()
      return normalized.isEmpty ? nil : normalized
    }
    let normalizedLegacy = unlistedLegacyAnnounce?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let nonEmptyLegacy = (normalizedLegacy?.isEmpty == false) ? normalizedLegacy : nil
    guard !normalizedTiers.isEmpty || nonEmptyLegacy != nil else { return nil }
    var canonical = "\(normalizedTiers.count):"
    for tier in normalizedTiers {
      canonical += "\(tier.count):"
      for url in tier {
        canonical += "\(url.utf8.count):\(url);"
      }
    }
    if let nonEmptyLegacy {
      canonical += "legacy:\(nonEmptyLegacy.utf8.count):\(nonEmptyLegacy);"
    }
    return sha256Hex(Data(canonical.utf8))
  }

  /// Extracts announce tiers strictly from raw bencode bytes without partial fallbacks.
  public static func computeAnnounceSetFingerprint(fromRawTorrent data: Data) -> String? {
    guard let metadata = try? inspectRootAndExtractAnnounceTiers(from: data) else {
      return nil
    }
    return computeAnnounceSetFingerprint(
      tiers: metadata.tiers,
      unlistedLegacyAnnounce: metadata.unlistedLegacyAnnounce
    )
  }

  /// Rejects HTML web pages, magnet URIs, and non-bencode responses from HTTP export endpoints.
  public static func isAcceptableExportResponse(data: Data, contentType: String?) -> Bool {
    guard !data.isEmpty, data.first == UInt8(ascii: "d") else {
      return false
    }
    if let contentType = contentType?.lowercased() {
      if contentType.contains("text/html")
        || contentType.contains("application/xhtml")
        || contentType.contains("application/json")
      {
        return false
      }
    }
    if let prefix = String(data: data.prefix(64), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    {
      if prefix.hasPrefix("<!doctype")
        || prefix.hasPrefix("<html")
        || prefix.hasPrefix("magnet:?")
      {
        return false
      }
    }
    return true
  }

  /// Sanitizes an untrusted filename and fallback stem into a safe basename.
  public static func sanitizeFilename(_ raw: String, fallbackStem: String) -> String {
    let safeStem = sanitizeBasenameComponent(fallbackStem, defaultValue: "torrent")
    let stripped = raw.replacingOccurrences(of: "\\", with: "/")
    let last = stripped.split(separator: "/").last.map(String.init) ?? ""
    var cleaned =
      last
      .replacingOccurrences(of: "\0", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
      cleaned = "\(safeStem).torrent"
    }
    if !cleaned.lowercased().hasSuffix(".torrent") {
      cleaned += ".torrent"
    }
    // Keep filenames comfortably below NAME_MAX (255 bytes).
    if cleaned.utf8.count > 200 {
      cleaned = "\(safeStem).torrent"
    }
    return cleaned
  }

  private static func sanitizeBasenameComponent(_ raw: String, defaultValue: String) -> String {
    let stripped = raw.replacingOccurrences(of: "\\", with: "/")
    let last = stripped.split(separator: "/").last.map(String.init) ?? ""
    let filtered = String(
      last.unicodeScalars.filter { scalar in
        scalar.value != 0 && scalar != "/" && scalar != "\\"
      }
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !filtered.isEmpty, filtered != ".", filtered != ".." else {
      return defaultValue
    }
    var trimmed = ""
    for character in filtered {
      let next = trimmed + String(character)
      if next.utf8.count > 64 {
        break
      }
      trimmed = next
    }
    if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
      return defaultValue
    }
    return trimmed
  }

  /// Returns a lowercase SHA-256 hex digest of raw bytes.
  public static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private struct V2InfoSummary {
    let requiredLayerByteCounts: [Data: Int]
  }

  private struct ExtractedAnnounceMetadata {
    let tiers: [[String]]
    let unlistedLegacyAnnounce: String?
  }

  /// Validates root bencode framing, EOF, piece layers, and extracts announce tiers.
  private static func inspectRootAndExtractAnnounceTiers(
    from data: Data
  ) throws -> ExtractedAnnounceMetadata {
    var cursor = data.startIndex
    guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "d") else {
      throw TaskArchiveError.validationFailed("Root torrent value must be a bencode dictionary.")
    }
    cursor += 1
    var sawAnnounce = false
    var sawAnnounceList = false
    var announceURL: String?
    var announceListTiers: [[String]] = []
    var sawInfo = false
    var v2Info: V2InfoSummary?
    var pieceLayers: [Data: Int]?

    while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
      guard let keyData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
        throw TaskArchiveError.validationFailed("Invalid bencode dictionary key.")
      }
      let key = decodeBencodeString(keyData)

      if key == "announce" {
        guard !sawAnnounce else {
          throw TaskArchiveError.validationFailed("Duplicate announce key in torrent.")
        }
        sawAnnounce = true
        guard let valData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid announce URL entry.")
        }
        let value = decodeBencodeString(valData).trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
          announceURL = value
        }
      } else if key == "announce-list" {
        guard !sawAnnounceList else {
          throw TaskArchiveError.validationFailed("Duplicate announce-list key in torrent.")
        }
        sawAnnounceList = true
        guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "l") else {
          throw TaskArchiveError.validationFailed("Invalid announce-list container.")
        }
        cursor += 1
        while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
          guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "l") else {
            throw TaskArchiveError.validationFailed("Invalid announce-list tier.")
          }
          cursor += 1
          var tierURLs: [String] = []
          while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
            guard let entryData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
              throw TaskArchiveError.validationFailed("Invalid announce-list URL entry.")
            }
            let entry = decodeBencodeString(entryData)
              .trimmingCharacters(in: .whitespacesAndNewlines)
            if !entry.isEmpty {
              tierURLs.append(entry)
            }
          }
          guard cursor < data.endIndex else {
            throw TaskArchiveError.validationFailed("Unterminated announce-list tier.")
          }
          cursor += 1
          if !tierURLs.isEmpty {
            announceListTiers.append(tierURLs)
          }
        }
        guard cursor < data.endIndex else {
          throw TaskArchiveError.validationFailed("Unterminated announce-list.")
        }
        cursor += 1
      } else if key == "piece layers" {
        guard pieceLayers == nil else {
          throw TaskArchiveError.validationFailed("Duplicate BEP 52 piece layers dictionary.")
        }
        pieceLayers = try validatePieceLayers(in: data, cursor: &cursor)
      } else if key == "info" {
        guard !sawInfo else {
          throw TaskArchiveError.validationFailed("Duplicate info dictionary in torrent.")
        }
        sawInfo = true
        v2Info = try validateInfoFileTreeIfPresent(in: data, cursor: &cursor)
      } else {
        guard skipStrictBencodeValue(in: data, cursor: &cursor, depth: 1) else {
          throw TaskArchiveError.validationFailed("Malformed bencode field in torrent.")
        }
      }
    }

    guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "e") else {
      throw TaskArchiveError.validationFailed("Unterminated root torrent dictionary.")
    }
    cursor += 1
    guard cursor == data.endIndex else {
      throw TaskArchiveError.validationFailed("Unexpected trailing bytes after root dictionary.")
    }
    guard sawInfo else {
      throw TaskArchiveError.validationFailed("Torrent file is missing required info dictionary.")
    }
    try validateV2PieceLayersAssociation(v2Info: v2Info, pieceLayers: pieceLayers)
    if announceListTiers.isEmpty {
      return ExtractedAnnounceMetadata(
        tiers: announceURL.map { [[$0]] } ?? [],
        unlistedLegacyAnnounce: nil
      )
    }
    if let announceURL, !announceListTiers.contains(where: { $0.contains(announceURL) }) {
      return ExtractedAnnounceMetadata(
        tiers: announceListTiers,
        unlistedLegacyAnnounce: announceURL
      )
    }
    return ExtractedAnnounceMetadata(tiers: announceListTiers, unlistedLegacyAnnounce: nil)
  }

  private static func validatePieceLayers(
    in data: Data,
    cursor: inout Data.Index
  ) throws -> [Data: Int] {
    guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "d") else {
      throw TaskArchiveError.validationFailed("BEP 52 piece layers must be a dictionary.")
    }
    cursor += 1
    var layers: [Data: Int] = [:]
    while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
      guard let rootKey = readStrictBencodeBytes(from: data, cursor: &cursor),
        rootKey.count == 32,
        let layerBytes = readStrictBencodeBytes(from: data, cursor: &cursor),
        !layerBytes.isEmpty,
        layerBytes.count.isMultiple(of: 32)
      else {
        throw TaskArchiveError.validationFailed("Invalid or unsupported BEP 52 piece layer entry.")
      }
      guard layers.updateValue(layerBytes.count, forKey: rootKey) == nil else {
        throw TaskArchiveError.validationFailed("Duplicate BEP 52 piece layer root entry.")
      }
    }
    guard cursor < data.endIndex else {
      throw TaskArchiveError.validationFailed("Unterminated BEP 52 piece layers dictionary.")
    }
    cursor += 1
    return layers
  }

  private static func validateV2PieceLayersAssociation(
    v2Info: V2InfoSummary?,
    pieceLayers: [Data: Int]?
  ) throws {
    guard let v2Info else {
      if pieceLayers != nil {
        throw TaskArchiveError.validationFailed("Unexpected BEP 52 piece layers in non-v2 torrent.")
      }
      return
    }
    let required = v2Info.requiredLayerByteCounts
    if required.isEmpty {
      if let pieceLayers, !pieceLayers.isEmpty {
        throw TaskArchiveError.validationFailed(
          "Unexpected BEP 52 piece layer entry without a matching multi-piece file."
        )
      }
      return
    }
    guard let pieceLayers else {
      throw TaskArchiveError.validationFailed("Missing required BEP 52 piece layers dictionary.")
    }
    guard pieceLayers.count == required.count else {
      throw TaskArchiveError.validationFailed(
        "BEP 52 piece layers entries do not match multi-piece files."
      )
    }
    for (root, expectedByteCount) in required {
      guard let actualByteCount = pieceLayers[root] else {
        throw TaskArchiveError.validationFailed("Missing BEP 52 piece layer for multi-piece file.")
      }
      guard actualByteCount == expectedByteCount else {
        throw TaskArchiveError.validationFailed(
          "BEP 52 piece layer byte count does not match expected piece count."
        )
      }
    }
  }

  private struct V2FileLeafSummary {
    let path: [String]
    let length: Int64
    let isPadding: Bool
  }

  /// Validates BEP 52 file tree and returns required piece layers for v2 or hybrid torrents.
  private static func validateInfoFileTreeIfPresent(
    in data: Data,
    cursor: inout Data.Index
  ) throws -> V2InfoSummary? {
    guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "d") else {
      throw TaskArchiveError.validationFailed("Torrent info value must be a dictionary.")
    }
    cursor += 1
    var seenKeys = Set<Data>()
    var metaVersion: Int64?
    var pieceLength: Int64?
    var fileTreeRange: Range<Data.Index>?
    var v1SingleLength: Int64?
    var v1FilesRange: Range<Data.Index>?
    var hasV1Pieces = false
    var rawName: String?
    var rawNameUTF8: String?
    while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
      guard let keyData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
        throw TaskArchiveError.validationFailed("Invalid key in info dictionary.")
      }
      guard seenKeys.insert(keyData).inserted else {
        throw TaskArchiveError.validationFailed("Duplicate key in info dictionary.")
      }
      let key = decodeBencodeString(keyData)
      let valueStart = cursor
      if key == "meta version" {
        guard let value = readStrictBencodeInt(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid meta version integer.")
        }
        metaVersion = value
      } else if key == "piece length" {
        guard let value = readStrictBencodeInt(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid piece length integer.")
        }
        pieceLength = value
      } else if key == "length" {
        guard let value = readStrictBencodeInt(from: data, cursor: &cursor), value >= 0 else {
          throw TaskArchiveError.validationFailed("Invalid length integer in info dictionary.")
        }
        v1SingleLength = value
      } else if key == "name" {
        guard let nameBytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid name in info dictionary.")
        }
        rawName = decodeBencodeString(nameBytes)
      } else if key == "name.utf-8" {
        guard let nameBytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid name.utf-8 in info dictionary.")
        }
        rawNameUTF8 = decodeBencodeString(nameBytes)
      } else {
        guard skipStrictBencodeValue(in: data, cursor: &cursor, depth: 2) else {
          throw TaskArchiveError.validationFailed("Malformed value inside info dictionary.")
        }
        if key == "file tree" {
          fileTreeRange = valueStart..<cursor
        } else if key == "files" {
          v1FilesRange = valueStart..<cursor
        } else if key == "pieces" {
          hasV1Pieces = true
        }
      }
    }
    guard cursor < data.endIndex else {
      throw TaskArchiveError.validationFailed("Unterminated info dictionary.")
    }
    cursor += 1
    if metaVersion == 2 {
      guard let validPieceLength = pieceLength,
        validPieceLength >= 16_384,
        validPieceLength.nonzeroBitCount == 1
      else {
        throw TaskArchiveError.validationFailed("Invalid piece length in BEP 52 info dictionary.")
      }
      guard let range = fileTreeRange else {
        throw TaskArchiveError.validationFailed("BEP 52 torrent is missing required file tree.")
      }
      var requiredLayerByteCounts: [Data: Int] = [:]
      var fileLengthsByRoot: [Data: Int64] = [:]
      var leaves: [V2FileLeafSummary] = []
      var treeCursor = range.lowerBound
      try validateV2FileTreeNode(
        in: data,
        cursor: &treeCursor,
        end: range.upperBound,
        depth: 0,
        pathPrefix: [],
        pieceLength: validPieceLength,
        requiredLayerByteCounts: &requiredLayerByteCounts,
        fileLengthsByRoot: &fileLengthsByRoot,
        leaves: &leaves
      )
      guard treeCursor == range.upperBound else {
        throw TaskArchiveError.validationFailed("Trailing bytes in BEP 52 file tree.")
      }
      if hasV1Pieces {
        let torrentName = rawNameUTF8 ?? rawName
        try validateHybridFileTreeMatchesV1Layout(
          data: data,
          v2Leaves: leaves,
          v1SingleLength: v1SingleLength,
          v1FilesRange: v1FilesRange,
          torrentName: torrentName
        )
      }
      return V2InfoSummary(requiredLayerByteCounts: requiredLayerByteCounts)
    }
    return nil
  }

  private static func validateHybridFileTreeMatchesV1Layout(
    data: Data,
    v2Leaves: [V2FileLeafSummary],
    v1SingleLength: Int64?,
    v1FilesRange: Range<Data.Index>?,
    torrentName: String?
  ) throws {
    let v2NonPadding = v2Leaves.filter { !$0.isPadding }
    if let singleLength = v1SingleLength {
      guard v1FilesRange == nil else {
        throw TaskArchiveError.validationFailed("Hybrid torrent specifies both length and files.")
      }
      guard v2NonPadding.count == 1, v2NonPadding[0].length == singleLength else {
        throw TaskArchiveError.validationFailed(
          "Hybrid BEP 52 file tree does not match v1 single-file length."
        )
      }
      return
    }
    guard let filesRange = v1FilesRange else {
      throw TaskArchiveError.validationFailed("Hybrid torrent is missing v1 length or files.")
    }
    let v1NonPadding = try parseV1FilesForHybridCheck(in: data, range: filesRange)
    guard v2NonPadding.count == v1NonPadding.count else {
      throw TaskArchiveError.validationFailed(
        "Hybrid BEP 52 file tree file count does not match v1 files list."
      )
    }
    var v1ByPath: [[String]: Int64] = [:]
    v1ByPath.reserveCapacity(v1NonPadding.count)
    for entry in v1NonPadding {
      guard v1ByPath.updateValue(entry.length, forKey: entry.path) == nil else {
        throw TaskArchiveError.validationFailed("Duplicate path in hybrid v1 files list.")
      }
    }
    var v2ByPath: [[String]: Int64] = [:]
    v2ByPath.reserveCapacity(v2NonPadding.count)
    for leaf in v2NonPadding {
      guard v2ByPath.updateValue(leaf.length, forKey: leaf.path) == nil else {
        throw TaskArchiveError.validationFailed("Duplicate path in hybrid BEP 52 file tree.")
      }
    }
    if v2ByPath == v1ByPath {
      return
    }
    if let torrentName,
      !torrentName.isEmpty,
      v2NonPadding.allSatisfy({ $0.path.count >= 2 && $0.path[0] == torrentName })
    {
      var strippedByPath: [[String]: Int64] = [:]
      strippedByPath.reserveCapacity(v2NonPadding.count)
      for leaf in v2NonPadding {
        let relative = Array(leaf.path.dropFirst())
        guard strippedByPath.updateValue(leaf.length, forKey: relative) == nil else {
          throw TaskArchiveError.validationFailed("Duplicate path in hybrid BEP 52 file tree.")
        }
      }
      if strippedByPath == v1ByPath {
        return
      }
    }
    throw TaskArchiveError.validationFailed(
      "Hybrid BEP 52 file tree does not match v1 files layout."
    )
  }

  private static func parseV1FilesForHybridCheck(
    in data: Data,
    range: Range<Data.Index>
  ) throws -> [(path: [String], length: Int64)] {
    var cursor = range.lowerBound
    let end = range.upperBound
    guard cursor < end, data[cursor] == UInt8(ascii: "l") else {
      throw TaskArchiveError.validationFailed("Hybrid v1 files value must be a list.")
    }
    cursor += 1
    var results: [(path: [String], length: Int64)] = []
    while cursor < end && data[cursor] != UInt8(ascii: "e") {
      guard cursor < end, data[cursor] == UInt8(ascii: "d") else {
        throw TaskArchiveError.validationFailed("Hybrid v1 file entry must be a dictionary.")
      }
      cursor += 1
      var seenKeys = Set<Data>()
      var length: Int64?
      var path: [String]?
      var pathUTF8: [String]?
      var isPadding = false
      while cursor < end && data[cursor] != UInt8(ascii: "e") {
        guard let keyData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid key in hybrid v1 file entry.")
        }
        guard seenKeys.insert(keyData).inserted else {
          throw TaskArchiveError.validationFailed("Duplicate key in hybrid v1 file entry.")
        }
        let key = decodeBencodeString(keyData)
        if key == "length" {
          guard let value = readStrictBencodeInt(from: data, cursor: &cursor), value >= 0 else {
            throw TaskArchiveError.validationFailed("Invalid length in hybrid v1 file entry.")
          }
          length = value
        } else if key == "attr" {
          guard let attrBytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
            throw TaskArchiveError.validationFailed("Invalid attr in hybrid v1 file entry.")
          }
          isPadding = decodeBencodeString(attrBytes).contains("p")
        } else if key == "path" {
          path = try readStrictBencodeStringList(from: data, cursor: &cursor, end: end)
        } else if key == "path.utf-8" {
          pathUTF8 = try readStrictBencodeStringList(from: data, cursor: &cursor, end: end)
        } else {
          guard skipStrictBencodeValue(in: data, cursor: &cursor, depth: 3) else {
            throw TaskArchiveError.validationFailed("Malformed value in hybrid v1 file entry.")
          }
        }
      }
      guard cursor < end else {
        throw TaskArchiveError.validationFailed("Unterminated hybrid v1 file entry.")
      }
      cursor += 1
      guard let fileLength = length, let filePath = pathUTF8 ?? path, !filePath.isEmpty else {
        throw TaskArchiveError.validationFailed("Hybrid v1 file entry missing length or path.")
      }
      if !isPadding {
        results.append((path: filePath, length: fileLength))
      }
    }
    guard cursor < end else {
      throw TaskArchiveError.validationFailed("Unterminated hybrid v1 files list.")
    }
    cursor += 1
    guard cursor == end else {
      throw TaskArchiveError.validationFailed("Trailing bytes in hybrid v1 files list.")
    }
    return results
  }

  private static func readStrictBencodeStringList(
    from data: Data,
    cursor: inout Data.Index,
    end: Data.Index
  ) throws -> [String] {
    guard cursor < end, data[cursor] == UInt8(ascii: "l") else {
      throw TaskArchiveError.validationFailed("Hybrid v1 file path must be a list.")
    }
    cursor += 1
    var items: [String] = []
    while cursor < end && data[cursor] != UInt8(ascii: "e") {
      guard let bytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
        throw TaskArchiveError.validationFailed("Invalid path component in hybrid v1 file.")
      }
      items.append(decodeBencodeString(bytes))
    }
    guard cursor < end else {
      throw TaskArchiveError.validationFailed("Unterminated hybrid v1 file path list.")
    }
    cursor += 1
    return items
  }

  private static func validateV2FileTreeNode(
    in data: Data,
    cursor: inout Data.Index,
    end: Data.Index,
    depth: Int,
    pathPrefix: [String],
    pieceLength: Int64,
    requiredLayerByteCounts: inout [Data: Int],
    fileLengthsByRoot: inout [Data: Int64],
    leaves: inout [V2FileLeafSummary]
  ) throws {
    guard depth < TorrentFileParser.maxBencodeDepth,
      cursor < end,
      data[cursor] == UInt8(ascii: "d")
    else {
      throw TaskArchiveError.validationFailed("Invalid BEP 52 file tree dictionary.")
    }
    cursor += 1
    var seenKeys = Set<Data>()
    var entryCount = 0
    var sawLeaf = false
    while cursor < end && data[cursor] != UInt8(ascii: "e") {
      guard let nameData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
        throw TaskArchiveError.validationFailed("Invalid BEP 52 file tree key.")
      }
      guard seenKeys.insert(nameData).inserted else {
        throw TaskArchiveError.validationFailed("Duplicate key in BEP 52 file tree dictionary.")
      }
      let name = decodeBencodeString(nameData)
      entryCount += 1
      if name.isEmpty {
        sawLeaf = true
        let leaf = try validateV2FileLeaf(
          in: data,
          cursor: &cursor,
          end: end,
          path: pathPrefix,
          pieceLength: pieceLength,
          requiredLayerByteCounts: &requiredLayerByteCounts,
          fileLengthsByRoot: &fileLengthsByRoot
        )
        leaves.append(leaf)
      } else {
        guard name != ".",
          name != "..",
          !name.contains("/"),
          !name.contains("\0")
        else {
          throw TaskArchiveError.validationFailed("Invalid path component in BEP 52 file tree.")
        }
        try validateV2FileTreeNode(
          in: data,
          cursor: &cursor,
          end: end,
          depth: depth + 1,
          pathPrefix: pathPrefix + [name],
          pieceLength: pieceLength,
          requiredLayerByteCounts: &requiredLayerByteCounts,
          fileLengthsByRoot: &fileLengthsByRoot,
          leaves: &leaves
        )
      }
    }
    guard cursor < end, entryCount > 0, !(sawLeaf && entryCount > 1) else {
      throw TaskArchiveError.validationFailed("Invalid or empty BEP 52 file tree node.")
    }
    cursor += 1
  }

  private static func validateV2FileLeaf(
    in data: Data,
    cursor: inout Data.Index,
    end: Data.Index,
    path: [String],
    pieceLength: Int64,
    requiredLayerByteCounts: inout [Data: Int],
    fileLengthsByRoot: inout [Data: Int64]
  ) throws -> V2FileLeafSummary {
    guard cursor < end, data[cursor] == UInt8(ascii: "d") else {
      throw TaskArchiveError.validationFailed("BEP 52 file leaf must be a dictionary.")
    }
    cursor += 1
    var seenKeys = Set<Data>()
    var length: Int64?
    var piecesRoot: Data?
    var isPadding = false
    while cursor < end && data[cursor] != UInt8(ascii: "e") {
      guard let keyData = readStrictBencodeBytes(from: data, cursor: &cursor) else {
        throw TaskArchiveError.validationFailed("Invalid key in BEP 52 file leaf.")
      }
      guard seenKeys.insert(keyData).inserted else {
        throw TaskArchiveError.validationFailed("Duplicate key in BEP 52 file leaf dictionary.")
      }
      let key = decodeBencodeString(keyData)
      if key == "length" {
        guard let value = readStrictBencodeInt(from: data, cursor: &cursor), value >= 0 else {
          throw TaskArchiveError.validationFailed("Invalid length in BEP 52 file leaf.")
        }
        length = value
      } else if key == "pieces root" {
        guard let bytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid pieces root in BEP 52 file leaf.")
        }
        piecesRoot = bytes
      } else if key == "attr" {
        guard let attrBytes = readStrictBencodeBytes(from: data, cursor: &cursor) else {
          throw TaskArchiveError.validationFailed("Invalid attr in BEP 52 file leaf.")
        }
        isPadding = decodeBencodeString(attrBytes).contains("p")
      } else {
        guard skipStrictBencodeValue(in: data, cursor: &cursor, depth: 2) else {
          throw TaskArchiveError.validationFailed("Malformed value in BEP 52 file leaf.")
        }
      }
    }
    guard cursor < end, let fileLength = length else {
      throw TaskArchiveError.validationFailed("BEP 52 file leaf missing required length.")
    }
    if fileLength > 0 && !isPadding {
      guard let root = piecesRoot, root.count == 32 else {
        throw TaskArchiveError.validationFailed("BEP 52 file leaf missing 32-byte pieces root.")
      }
      if let existingLength = fileLengthsByRoot[root], existingLength != fileLength {
        throw TaskArchiveError.validationFailed(
          "Conflicting BEP 52 file lengths share the same pieces root."
        )
      }
      fileLengthsByRoot[root] = fileLength
      if fileLength > pieceLength {
        let expectedPieceCount = 1 + (fileLength - 1) / pieceLength
        guard expectedPieceCount <= Int64(Int.max / 32) else {
          throw TaskArchiveError.validationFailed("BEP 52 file piece layer size overflow.")
        }
        let expectedByteCount = Int(expectedPieceCount) * 32
        requiredLayerByteCounts[root] = expectedByteCount
      }
    }
    cursor += 1
    return V2FileLeafSummary(path: path, length: fileLength, isPadding: isPadding)
  }

  private static func readStrictBencodeInt(from data: Data, cursor: inout Data.Index) -> Int64? {
    guard cursor < data.endIndex, data[cursor] == UInt8(ascii: "i") else { return nil }
    cursor += 1
    let start = cursor
    while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
      cursor += 1
    }
    guard cursor < data.endIndex, cursor > start,
      let str = String(data: data[start..<cursor], encoding: .ascii),
      let value = Int64(str)
    else {
      return nil
    }
    cursor += 1
    return value
  }

  private static func decodeBencodeString(_ data: Data) -> String {
    String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
  }

  private static func readStrictBencodeBytes(from data: Data, cursor: inout Data.Index) -> Data? {
    let start = cursor
    while cursor < data.endIndex && data[cursor] != UInt8(ascii: ":") {
      cursor += 1
    }
    guard cursor < data.endIndex else { return nil }
    let lenSlice = data[start..<cursor]
    guard !lenSlice.isEmpty,
      lenSlice.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
      let lenStr = String(data: lenSlice, encoding: .ascii),
      let length = Int(lenStr),
      length >= 0
    else {
      return nil
    }
    cursor += 1
    guard length <= data.endIndex - cursor else { return nil }
    let end = cursor + length
    let slice = data[cursor..<end]
    cursor = end
    return slice
  }

  private static func skipStrictBencodeValue(
    in data: Data,
    cursor: inout Data.Index,
    depth: Int
  ) -> Bool {
    guard depth < TorrentFileParser.maxBencodeDepth, cursor < data.endIndex else { return false }
    switch data[cursor] {
    case UInt8(ascii: "i"):
      cursor += 1
      let start = cursor
      while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
        cursor += 1
      }
      guard cursor < data.endIndex, cursor > start,
        let str = String(data: data[start..<cursor], encoding: .ascii),
        Int64(str) != nil
      else {
        return false
      }
      cursor += 1
      return true
    case UInt8(ascii: "l"):
      cursor += 1
      while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
        if !skipStrictBencodeValue(in: data, cursor: &cursor, depth: depth + 1) {
          return false
        }
      }
      guard cursor < data.endIndex else { return false }
      cursor += 1
      return true
    case UInt8(ascii: "d"):
      cursor += 1
      while cursor < data.endIndex && data[cursor] != UInt8(ascii: "e") {
        guard readStrictBencodeBytes(from: data, cursor: &cursor) != nil,
          skipStrictBencodeValue(in: data, cursor: &cursor, depth: depth + 1)
        else {
          return false
        }
      }
      guard cursor < data.endIndex else { return false }
      cursor += 1
      return true
    case UInt8(ascii: "0")...UInt8(ascii: "9"):
      return readStrictBencodeBytes(from: data, cursor: &cursor) != nil
    default:
      return false
    }
  }
}

/// Output pairing a task resolution result with optional validated original bytes.
public struct TaskResolvedEntry: Sendable {
  /// Explicit resolution result for the task.
  public let result: TaskOriginalResolutionResult
  /// Validated candidate retained in memory only when status is validated.
  public let candidate: ValidatedTorrentCandidate?

  /// Creates a resolved task entry.
  public init(result: TaskOriginalResolutionResult, candidate: ValidatedTorrentCandidate?) {
    self.result = result
    self.candidate = candidate
  }
}

/// Read-only resolver matching selected tasks to validated original torrent files.
public enum TaskMetadataResolver: Sendable {
  /// Resolves one explicit outcome per task across optional backend export and folder index.
  public static func resolve(
    taskIDs: [TorrentID],
    sourceEvidenceByTaskID: [String: TaskTrackerEvidence] = [:],
    folderIndex: TaskMetadataFolderIndex? = nil,
    explicitCandidatesByTaskID: [String: [ValidatedTorrentCandidate]] = [:],
    backend: (any TorrentBackend)? = nil,
    expectedProfileEpoch: UInt64? = nil,
    options: TaskMetadataResolutionOptions = TaskMetadataResolutionOptions()
  ) async throws -> [TaskResolvedEntry] {
    // Normalize dictionary keys up front so uppercase hashes cannot bypass checks.
    var normalizedEvidence: [String: TaskTrackerEvidence] = [:]
    normalizedEvidence.reserveCapacity(sourceEvidenceByTaskID.count)
    for (rawKey, value) in sourceEvidenceByTaskID {
      let key = TorrentID.normalize(rawKey)
      if let existing = normalizedEvidence[key], existing != value {
        throw TaskArchiveError.validationFailed(
          "Conflicting tracker evidence entries matched the same normalized task identity."
        )
      }
      normalizedEvidence[key] = value
    }

    var normalizedExplicit: [String: [ValidatedTorrentCandidate]] = [:]
    normalizedExplicit.reserveCapacity(explicitCandidatesByTaskID.count)
    for (rawKey, list) in explicitCandidatesByTaskID {
      let key = TorrentID.normalize(rawKey)
      var merged = normalizedExplicit[key] ?? []
      for item in list where !merged.contains(where: { $0.rawSHA256 == item.rawSHA256 }) {
        merged.append(item)
      }
      normalizedExplicit[key] = merged
    }

    var entries: [TaskResolvedEntry] = []
    entries.reserveCapacity(taskIDs.count)
    var totalRetainedBytes = 0
    var retainedDigests = Set<String>()

    for taskID in taskIDs {
      try Task.checkCancellation()
      let key = taskID.rawValue

      guard !taskID.isFallbackTransmissionID, taskID.isCanonicalInfoHash else {
        entries.append(
          TaskResolvedEntry(
            result: TaskOriginalResolutionResult(
              taskID: key,
              status: .unresolvedIdentity,
              confirmation: .rejected,
              provenance: .unknown,
              reason: "Task identifier is not a canonical v1 or v2 infohash.",
              nextAction: "Refresh daemon metadata or supply a torrent with a canonical infohash."
            ),
            candidate: nil
          )
        )
        continue
      }

      var candidates: [ValidatedTorrentCandidate] = []
      var seenDigests = Set<String>()
      var exportErrorResult: TaskOriginalResolutionResult?

      func appendCandidate(_ candidate: ValidatedTorrentCandidate) throws {
        guard seenDigests.insert(candidate.rawSHA256).inserted else { return }
        if !retainedDigests.contains(candidate.rawSHA256) {
          guard candidate.rawData.count <= options.maxItemBytes else {
            throw TaskArchiveError.validationFailed(
              "Candidate torrent file exceeded the maximum item size limit."
            )
          }
          guard totalRetainedBytes <= options.maxTotalBytes,
            candidate.rawData.count <= options.maxTotalBytes - totalRetainedBytes
          else {
            throw TaskArchiveError.validationFailed(
              "Total in-memory metadata size exceeded the configured safety limit."
            )
          }
          retainedDigests.insert(candidate.rawSHA256)
          totalRetainedBytes += candidate.rawData.count
        }
        candidates.append(candidate)
      }

      if let explicit = normalizedExplicit[key] {
        for candidate in explicit {
          try appendCandidate(candidate)
        }
      }

      if let indexed = folderIndex?.candidatesByIdentity[key] {
        for candidate in indexed {
          try appendCandidate(candidate)
        }
      }

      if candidates.isEmpty, let backend {
        let exportOutcome = try await backend.exportTorrentFile(
          id: taskID,
          timeout: 15,
          expectedEpoch: expectedProfileEpoch
        )
        switch exportOutcome {
        case .exported(let data, let contentType):
          if !TaskMetadataValidator.isAcceptableExportResponse(
            data: data,
            contentType: contentType
          ) {
            exportErrorResult = TaskOriginalResolutionResult(
              taskID: key,
              status: .unsupportedFormat,
              confirmation: .rejected,
              provenance: .qbittorrentExport,
              reason: "Backend returned non-torrent content instead of bencode metadata.",
              nextAction: "Supply a validated original .torrent file manually."
            )
          } else {
            let candidate: ValidatedTorrentCandidate?
            do {
              candidate = try TaskMetadataValidator.validateCandidate(
                data: data,
                suggestedFilename: "\(key).torrent",
                provenance: .qbittorrentExport,
                maxBytes: options.maxItemBytes
              )
            } catch {
              candidate = nil
              exportErrorResult = TaskOriginalResolutionResult(
                taskID: key,
                status: .unsupportedFormat,
                confirmation: .rejected,
                provenance: .qbittorrentExport,
                reason: error.localizedDescription,
                nextAction: "Supply a validated original .torrent file manually."
              )
            }
            if let candidate {
              try appendCandidate(candidate)
            }
          }
        case .unsupported(let reason):
          exportErrorResult = TaskOriginalResolutionResult(
            taskID: key,
            status: .unavailableSource,
            confirmation: .rejected,
            provenance: .qbittorrentExport,
            reason: reason,
            nextAction: "Select an approved local metadata folder or original .torrent file."
          )
        case .denied(let reason):
          exportErrorResult = TaskOriginalResolutionResult(
            taskID: key,
            status: .unavailableSource,
            confirmation: .rejected,
            provenance: .qbittorrentExport,
            reason: reason,
            nextAction: "Verify backend permissions or supply an approved metadata folder."
          )
        case .missing(let reason):
          exportErrorResult = TaskOriginalResolutionResult(
            taskID: key,
            status: .needsOriginalFile,
            confirmation: .rejected,
            provenance: .qbittorrentExport,
            reason: reason,
            nextAction: "Locate and validate the original .torrent file from backup storage."
          )
        case .conflict(let reason):
          exportErrorResult = TaskOriginalResolutionResult(
            taskID: key,
            status: .conflict,
            confirmation: .rejected,
            provenance: .qbittorrentExport,
            reason: reason,
            nextAction: "Review the task identity and provide a trusted original .torrent file."
          )
        case .unavailable(let reason):
          exportErrorResult = TaskOriginalResolutionResult(
            taskID: key,
            status: .unavailableSource,
            confirmation: .rejected,
            provenance: .qbittorrentExport,
            reason: reason,
            nextAction: "Reconnect to the source daemon or scan an offline metadata folder."
          )
        }
      }

      if candidates.isEmpty {
        if let exportErrorResult {
          entries.append(TaskResolvedEntry(result: exportErrorResult, candidate: nil))
        } else if (folderIndex?.hasUnavailableCoverage == true
          && (folderIndex?.scannedRootCount ?? 0) == 0)
          || (folderIndex?.readFailureCount ?? 0) > 0
        {
          let allUnavailable =
            folderIndex?.hasUnavailableCoverage == true
            && (folderIndex?.scannedRootCount ?? 0) == 0
          let reason =
            allUnavailable
            ? "All configured metadata folders are unavailable or unmounted."
            : "One or more metadata files or folders could not be read."
          let nextAction =
            allUnavailable
            ? "Mount the metadata folder and run discovery again."
            : "Check metadata folder permissions and run discovery again."
          entries.append(
            TaskResolvedEntry(
              result: TaskOriginalResolutionResult(
                taskID: key,
                status: .unavailableSource,
                confirmation: .rejected,
                provenance: .approvedMetadataFolder,
                reason: reason,
                nextAction: nextAction
              ),
              candidate: nil
            )
          )
        } else {
          entries.append(
            TaskResolvedEntry(
              result: TaskOriginalResolutionResult(
                taskID: key,
                status: .needsOriginalFile,
                confirmation: .rejected,
                provenance: .unknown,
                reason: "No matching validated original .torrent file was found.",
                nextAction: "Provide the original .torrent file from backup storage."
              ),
              candidate: nil
            )
          )
        }
        continue
      }

      // Confirm identity match for every candidate.
      let matchingCandidates = candidates.filter { $0.canonicalIdentities.contains(key) }
      guard !matchingCandidates.isEmpty else {
        entries.append(
          TaskResolvedEntry(
            result: TaskOriginalResolutionResult(
              taskID: key,
              status: .unresolvedIdentity,
              confirmation: .rejected,
              provenance: candidates[0].provenance,
              reason: "Candidate infohash does not match the requested canonical task identity.",
              nextAction: "Supply an original .torrent file matching the expected infohash."
            ),
            candidate: nil
          )
        )
        continue
      }

      // Multiple distinct candidate variants must be retained for review, never auto-picked.
      if matchingCandidates.count > 1 {
        let digests = matchingCandidates.map(\.rawSHA256).sorted()
        let hosts = Array(
          Set(matchingCandidates.flatMap(\.sanitizedTrackerHosts))
        ).sorted()
        entries.append(
          TaskResolvedEntry(
            result: TaskOriginalResolutionResult(
              taskID: key,
              status: .conflict,
              confirmation: .rejected,
              provenance: matchingCandidates[0].provenance,
              reason: "Multiple conflicting .torrent variants matched the same infohash.",
              nextAction: "Inspect sanitized hosts and supply the trusted original file.",
              infoHashV1: matchingCandidates[0].infoHashV1,
              infoHashV2: matchingCandidates[0].infoHashV2,
              sanitizedTrackerHosts: hosts,
              conflictVariantDigests: digests
            ),
            candidate: nil
          )
        )
        continue
      }

      let candidate = matchingCandidates[0]
      if let evidence = normalizedEvidence[key] {
        if let mismatchReason = trackerMismatchReason(candidate: candidate, evidence: evidence) {
          entries.append(
            TaskResolvedEntry(
              result: TaskOriginalResolutionResult(
                taskID: key,
                status: .trackerMismatch,
                confirmation: .rejected,
                provenance: candidate.provenance,
                reason: mismatchReason,
                nextAction: "Supply a trusted replacement .torrent matching current tracker state.",
                infoHashV1: candidate.infoHashV1,
                infoHashV2: candidate.infoHashV2,
                sanitizedTrackerHosts: candidate.sanitizedTrackerHosts
              ),
              candidate: nil
            )
          )
          continue
        }
        let isConfirmed = hasCompleteConfirmationEvidence(
          candidate: candidate,
          evidence: evidence
        )
        let confirmation: TaskConfirmationStatus =
          isConfirmed ? .independentlyConfirmed : .structurallyValid
        let reason =
          isConfirmed
          ? "Original file matched identity and trusted tracker evidence."
          : "Original file is structurally valid; source tracker evidence is incomplete."
        let nextAction =
          isConfirmed
          ? "Ready to embed inside the encrypted task archive."
          : "Verify private flag and complete announce configuration before recovery use."
        entries.append(
          TaskResolvedEntry(
            result: TaskOriginalResolutionResult(
              taskID: key,
              status: .validated,
              confirmation: confirmation,
              provenance: candidate.provenance,
              reason: reason,
              nextAction: nextAction,
              infoHashV1: candidate.infoHashV1,
              infoHashV2: candidate.infoHashV2,
              sanitizedTrackerHosts: candidate.sanitizedTrackerHosts,
              originalSHA256: candidate.rawSHA256
            ),
            candidate: candidate
          )
        )
      } else {
        entries.append(
          TaskResolvedEntry(
            result: TaskOriginalResolutionResult(
              taskID: key,
              status: .validated,
              confirmation: .structurallyValid,
              provenance: candidate.provenance,
              reason: "Original file is structurally valid; no live source confirmed trackers.",
              nextAction: "Confirm tracker hosts independently before migrating or restoring.",
              infoHashV1: candidate.infoHashV1,
              infoHashV2: candidate.infoHashV2,
              sanitizedTrackerHosts: candidate.sanitizedTrackerHosts,
              originalSHA256: candidate.rawSHA256
            ),
            candidate: candidate
          )
        )
      }
    }

    return entries
  }

  private static func trackerMismatchReason(
    candidate: ValidatedTorrentCandidate,
    evidence: TaskTrackerEvidence
  ) -> String? {
    if let expectedPrivate = evidence.isPrivate, candidate.isPrivate != expectedPrivate {
      return "Candidate private flag does not match current source evidence."
    }
    if !evidence.sanitizedHosts.isEmpty
      && candidate.sanitizedTrackerHosts != evidence.sanitizedHosts
    {
      return "Candidate tracker hosts do not match current source evidence."
    }
    if let expectedFingerprint = evidence.announceSetFingerprint,
      candidate.announceSetFingerprint != expectedFingerprint
    {
      return "Candidate announce configuration differs from current source evidence."
    }
    return nil
  }

  private static func hasCompleteConfirmationEvidence(
    candidate: ValidatedTorrentCandidate,
    evidence: TaskTrackerEvidence
  ) -> Bool {
    guard let expectedPrivate = evidence.isPrivate, candidate.isPrivate == expectedPrivate else {
      return false
    }
    guard !evidence.sanitizedHosts.isEmpty,
      candidate.sanitizedTrackerHosts == evidence.sanitizedHosts
    else {
      return false
    }
    guard let expectedFingerprint = evidence.announceSetFingerprint,
      !expectedFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      candidate.announceSetFingerprint == expectedFingerprint
    else {
      return false
    }
    return true
  }
}
