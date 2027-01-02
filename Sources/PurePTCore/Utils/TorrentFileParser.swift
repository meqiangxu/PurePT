import CryptoKit
import Foundation

/// Single file entry extracted from a `.torrent` file's `info` dictionary.
public struct TorrentParsedFile: Identifiable, Hashable, Sendable {
  /// Zero-based index matching Transmission's file array ordering.
  public let index: Int
  /// Path components from the torrent root directory to the file.
  public let pathComponents: [String]
  /// File length in bytes.
  public let length: Int64
  /// Whether this entry is marked as a BEP 47 padding file via the attr p flag.
  public let isPadding: Bool

  /// Stable identifier matching `index`.
  public var id: Int { index }

  /// Slash-joined relative path within the torrent payload.
  public var relativePath: String {
    pathComponents.joined(separator: "/")
  }

  /// Terminal filename component of `pathComponents`.
  public var fileName: String {
    pathComponents.last ?? relativePath
  }

  /// Creates a parsed `.torrent` file entry.
  public init(index: Int, pathComponents: [String], length: Int64, isPadding: Bool = false) {
    self.index = index
    self.pathComponents = pathComponents
    self.length = length
    self.isPadding = isPadding
  }
}

/// Parsed metadata and base64 payload extracted from a `.torrent` bencode document.
public struct TorrentFileMetadata: Hashable, Sendable {
  /// Source file or download URL, if known.
  public let sourceURL: URL?
  /// Display name of the torrent payload.
  public let name: String
  /// Total byte size summed across all files.
  public let totalSize: Int64
  /// Number of files contained in the torrent.
  public let fileCount: Int
  /// Parsed file entries in torrent order.
  public let files: [TorrentParsedFile]
  /// Primary announce URL, if present.
  public let announceURL: String?
  /// Tracker host derived from announce URLs, if available.
  public let trackerHost: String?
  /// Normalized hosts from every announce tier, without paths, userinfo or query values.
  public let trackerHosts: [String]
  /// Whether the `private` info flag is set to `1`.
  public let isPrivate: Bool
  /// Declared `private` info flag (`true` for `1`, `false` for `0`, `nil` when missing or
  /// unsupported).
  public let privateFlag: Bool?
  /// Declared BitTorrent `meta version` integer when present in the `info` dictionary.
  public let metaVersion: Int?
  /// Raw `.torrent` file byte count.
  public let torrentFileBytes: Int64
  /// Base64-encoded raw `.torrent` file contents ready for RPC submission.
  public let metainfoBase64: String
  /// Piece byte length declared in the info dictionary, if present.
  public let pieceLength: Int64?
  /// Number of 20-byte SHA-1 piece hashes present in `info.pieces`.
  public let pieceCount: Int
  /// Optional `info.source` tag.
  public let source: String?
  /// Optional root `comment` string.
  public let comment: String?
  /// Optional root `created by` client signature.
  public let createdBy: String?
  /// Lowercase hexadecimal info-hash computed over raw `info` bencode bytes (40-char SHA-1 for
  /// v1/hybrid torrents, 64-char SHA-256 for pure BitTorrent v2 torrents).
  public let infoHash: String?
  /// Alternate identity for hybrid torrents on daemons that prefer v2 wire IDs.
  public let hybridInfoHashV2: String?
  /// Whether the parser decoded a complete, supported file layout (`length`, `files`, or
  /// BEP 52 `file tree`). `false` distinguishes unsupported or incomplete layouts from known
  /// zero-byte downloads.
  public let hasKnownFileLayout: Bool
  /// Whether `files[*].pathComponents` already include the root directory component (true for
  /// BEP 52 `file tree` layouts, false for v1/hybrid `info.files` and single-file entries).
  public let filePathsIncludeRoot: Bool

  /// Creates parsed torrent file metadata.
  public init(
    sourceURL: URL?,
    name: String,
    totalSize: Int64,
    fileCount: Int,
    files: [TorrentParsedFile],
    announceURL: String?,
    trackerHost: String?,
    isPrivate: Bool,
    torrentFileBytes: Int64,
    metainfoBase64: String,
    pieceLength: Int64? = nil,
    pieceCount: Int = 0,
    source: String? = nil,
    comment: String? = nil,
    createdBy: String? = nil,
    infoHash: String? = nil,
    hybridInfoHashV2: String? = nil,
    hasKnownFileLayout: Bool = true,
    filePathsIncludeRoot: Bool = false,
    trackerHosts: [String] = [],
    privateFlag: Bool? = nil,
    metaVersion: Int? = nil
  ) {
    self.sourceURL = sourceURL
    self.name = name
    self.totalSize = totalSize
    self.fileCount = fileCount
    self.files = files
    self.announceURL = announceURL
    self.trackerHost = trackerHost
    self.trackerHosts = trackerHosts
    self.isPrivate = isPrivate
    self.privateFlag = privateFlag
    self.metaVersion = metaVersion
    self.torrentFileBytes = torrentFileBytes
    self.metainfoBase64 = metainfoBase64
    self.pieceLength = pieceLength
    self.pieceCount = pieceCount
    self.source = source
    self.comment = comment
    self.createdBy = createdBy
    self.infoHash = infoHash
    self.hybridInfoHashV2 = hybridInfoHashV2
    self.hasKnownFileLayout = hasKnownFileLayout
    self.filePathsIncludeRoot = filePathsIncludeRoot
  }
}

/// Bounded bencode parser extracting metadata and file lists from `.torrent` files.
public enum TorrentFileParser {
  /// Maximum accepted `.torrent` file size (64 MiB).
  public static let maxTorrentFileBytes: Int = 64 * 1024 * 1024
  /// Maximum allowed nested bencode container depth.
  public static let maxBencodeDepth: Int = 64

  /// Errors thrown when reading or decoding a `.torrent` file.
  public enum ParseError: LocalizedError, Equatable {
    /// File could not be read from disk.
    case unreadableFile(String)
    /// Input bytes do not conform to BitTorrent bencode structure.
    case invalidBencode
    /// Input file size exceeds `maxBytes`.
    case fileTooLarge(maxBytes: Int)

    /// Localized description of the parsing failure.
    public var errorDescription: String? {
      switch self {
      case .unreadableFile(let msg):
        return L10n.format("Could not read .torrent file: %@", msg)
      case .invalidBencode:
        return L10n.string("The selected file is not a valid BitTorrent (.torrent) file.")
      case .fileTooLarge(let maxBytes):
        return L10n.format(
          "The .torrent file exceeds the maximum supported size of %@.",
          Formatters.compactBytes(Int64(maxBytes))
        )
      }
    }
  }

  /// Reads and parses a `.torrent` file at `url`, enforcing `maxBytes` and `maxDepth`.
  public static func parse(
    url: URL,
    maxBytes: Int = maxTorrentFileBytes,
    maxDepth: Int = maxBencodeDepth,
    requirePayload: Bool = false
  ) throws -> TorrentFileMetadata {
    let safeMaxBytes = max(0, maxBytes)
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }

    if let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      fileSize > safeMaxBytes
    {
      throw ParseError.fileTooLarge(maxBytes: safeMaxBytes)
    }

    let data: Data
    do {
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      let readLimit = safeMaxBytes < Int.max ? safeMaxBytes + 1 : Int.max
      data = try handle.read(upToCount: readLimit) ?? Data()
    } catch {
      throw ParseError.unreadableFile(error.localizedDescription)
    }

    guard data.count <= safeMaxBytes else {
      throw ParseError.fileTooLarge(maxBytes: safeMaxBytes)
    }

    return try parse(
      data: data,
      sourceURL: url,
      maxBytes: safeMaxBytes,
      maxDepth: maxDepth,
      requirePayload: requirePayload
    )
  }

  /// Parses raw `.torrent` bencode data while enforcing size and nesting limits.
  public static func parse(
    data: Data,
    sourceURL: URL? = nil,
    maxBytes: Int = maxTorrentFileBytes,
    maxDepth: Int = maxBencodeDepth,
    requirePayload: Bool = false
  ) throws -> TorrentFileMetadata {
    let safeMaxBytes = max(0, maxBytes)
    guard data.count <= safeMaxBytes else {
      throw ParseError.fileTooLarge(maxBytes: safeMaxBytes)
    }

    var parser = BencodeDecoder(data: data, maxDepth: maxDepth)
    guard case .dictionary(let root) = try parser.decodeValue(depth: 0) else {
      throw ParseError.invalidBencode
    }

    let announceCandidates = extractAnnounceCandidates(from: root)
    let announce = announceCandidates.first
    let trackerHost: String? = announceCandidates.lazy.compactMap { candidate in
      guard let host = URL(string: candidate)?.host, !host.isEmpty else { return nil }
      return host
    }.first

    let fallbackName =
      nonEmptyString(sourceURL?.deletingPathExtension().lastPathComponent)
      ?? "Untitled Torrent"

    guard case .dictionary(let info) = root["info"] else {
      throw ParseError.invalidBencode
    }

    // Import requires a declared payload. Metadata inspection remains permissive,
    // and a present but unsupported file tree can still produce a limited preview.
    if requirePayload {
      if info["meta version"]?.intValue == 2 {
        guard let size = info["piece length"]?.intValue, size >= 16_384,
          size.nonzeroBitCount == 1
        else { throw ParseError.invalidBencode }
      }
      if info["meta version"]?.intValue == 2 && info["pieces"] == nil {
        guard info["length"] == nil, info["files"] == nil,
          case .dictionary(let tree) = info["file tree"], !tree.isEmpty
        else {
          throw ParseError.invalidBencode
        }
      } else {
        guard case .bytes(let pieces) = info["pieces"], !pieces.isEmpty,
          pieces.count.isMultiple(of: 20)
        else { throw ParseError.invalidBencode }
        if let length = info["length"]?.intValue {
          guard length >= 0, info["files"] == nil else { throw ParseError.invalidBencode }
        } else {
          guard case .list(let files) = info["files"], !files.isEmpty else {
            throw ParseError.invalidBencode
          }
        }
      }
    }

    let name =
      nonEmptyString(info["name.utf-8"]?.stringValue)
      ?? nonEmptyString(info["name"]?.stringValue)
      ?? fallbackName

    let rawPrivate = info["private"]?.intValue
    let isPrivate = rawPrivate == 1
    let privateFlag: Bool?
    switch rawPrivate {
    case 1: privateFlag = true
    case 0: privateFlag = false
    default: privateFlag = nil
    }
    let metaVersion = info["meta version"]?.intValue.flatMap { Int(exactly: $0) }
    let pieceLength = info["piece length"]?.intValue
    let pieceCount: Int
    if case .bytes(let piecesData) = info["pieces"] {
      pieceCount = piecesData.count / 20
    } else {
      pieceCount = 0
    }
    let source = nonEmptyString(info["source"]?.stringValue)
    let comment = nonEmptyString(root["comment"]?.stringValue)
    let createdBy = nonEmptyString(root["created by"]?.stringValue)
    let infoHash: String?
    var hybridInfoHashV2: String?
    if let infoRange = parser.infoRawRange {
      let isPureV2 = (info["meta version"]?.intValue == 2) && (info["pieces"] == nil)
      if isPureV2 {
        let digest = SHA256.hash(data: data[infoRange])
        infoHash = digest.map { String(format: "%02x", $0) }.joined()
      } else {
        if info["meta version"]?.intValue == 2 {
          hybridInfoHashV2 = SHA256.hash(data: data[infoRange])
            .map { String(format: "%02x", $0) }.joined()
        }
        let digest = Insecure.SHA1.hash(data: data[infoRange])
        infoHash = digest.map { String(format: "%02x", $0) }.joined()
      }
    } else {
      infoHash = nil
    }

    let totalSize: Int64
    let parsedFiles: [TorrentParsedFile]
    let hasKnownFileLayout: Bool
    let filePathsIncludeRoot: Bool
    if let singleLength = info["length"]?.intValue {
      let safeLength = max(0, singleLength)
      totalSize = safeLength
      parsedFiles = [
        TorrentParsedFile(index: 0, pathComponents: [name], length: safeLength)
      ]
      hasKnownFileLayout = singleLength >= 0
      filePathsIncludeRoot = false
    } else if case .list(let files) = info["files"] {
      var sum: Int64 = 0
      var extracted: [TorrentParsedFile] = []
      var hasInvalidFileLength = false
      extracted.reserveCapacity(files.count)
      for (idx, item) in files.enumerated() {
        guard case .dictionary(let fileDict) = item else {
          throw ParseError.invalidBencode
        }
        if requirePayload {
          guard let length = fileDict["length"]?.intValue, length >= 0,
            length <= Int64.max - sum,
            case .list(let path) = fileDict["path.utf-8"] ?? fileDict["path"],
            !path.isEmpty,
            path.allSatisfy({ nonEmptyString($0.stringValue).map(isValidPathComponent) == true })
          else { throw ParseError.invalidBencode }
        }
        let rawLength = fileDict["length"]?.intValue
        if rawLength == nil || (rawLength ?? -1) < 0 {
          hasInvalidFileLength = true
        }
        let safeLength = max(0, rawLength ?? 0)
        let attr = fileDict["attr"]?.stringValue ?? ""
        let isPadding = attr.contains("p")
        sum = sum.saturatingAdding(safeLength)
        let components = extractPathComponents(from: fileDict, fallbackIndex: idx)
        extracted.append(
          TorrentParsedFile(
            index: idx,
            pathComponents: components,
            length: safeLength,
            isPadding: isPadding
          )
        )
      }
      totalSize = sum
      parsedFiles = extracted
      hasKnownFileLayout = !extracted.isEmpty && !hasInvalidFileLength
      filePathsIncludeRoot = false
    } else if info["meta version"]?.intValue == 2, let fileTreeValue = info["file tree"] {
      let v2Result = try extractV2FileTree(from: fileTreeValue, validating: requirePayload)
      totalSize = v2Result.totalSize
      parsedFiles = v2Result.files
      hasKnownFileLayout = v2Result.isComplete
      filePathsIncludeRoot = v2Result.isComplete
    } else {
      totalSize = 0
      parsedFiles = []
      hasKnownFileLayout = false
      filePathsIncludeRoot = false
    }

    if requirePayload, info["pieces"] != nil {
      // Count padding in v1 and hybrid payloads. Avoid overflow for extreme file lengths.
      guard let pieceLength, pieceLength > 0, totalSize > 0,
        Int64(pieceCount) == 1 + (totalSize - 1) / pieceLength
      else { throw ParseError.invalidBencode }
    }

    return TorrentFileMetadata(
      sourceURL: sourceURL,
      name: name,
      totalSize: totalSize,
      fileCount: parsedFiles.count,
      files: parsedFiles,
      announceURL: announce,
      trackerHost: trackerHost,
      isPrivate: isPrivate,
      torrentFileBytes: Int64(data.count),
      metainfoBase64: data.base64EncodedString(),
      pieceLength: pieceLength,
      pieceCount: pieceCount,
      source: source,
      comment: comment,
      createdBy: createdBy,
      infoHash: infoHash,
      hybridInfoHashV2: hybridInfoHashV2,
      hasKnownFileLayout: hasKnownFileLayout,
      filePathsIncludeRoot: filePathsIncludeRoot,
      trackerHosts: announceCandidates.map(TrackerHitAndRunOverride.normalizeHost).filter {
        !$0.isEmpty
      },
      privateFlag: privateFlag,
      metaVersion: metaVersion
    )
  }

  private static func nonEmptyString(_ value: String?) -> String? {
    guard let value else { return nil }
    return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
  }

  private static func cleanedPathComponents(from value: BencodeValue?) -> [String]? {
    guard case .list(let entries) = value else { return nil }
    let cleaned = entries.compactMap { nonEmptyString($0.stringValue) }
    return cleaned.isEmpty ? nil : cleaned
  }

  private static func extractAnnounceCandidates(from root: [String: BencodeValue]) -> [String] {
    var candidates: [String] = []
    if let rawAnnounce = root["announce"]?.stringValue {
      let trimmed = rawAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        candidates.append(trimmed)
      }
    }
    if case .list(let tiers) = root["announce-list"] {
      for tier in tiers {
        guard case .list(let entries) = tier else { continue }
        for entry in entries {
          guard let raw = entry.stringValue else { continue }
          let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            candidates.append(trimmed)
          }
        }
      }
    }
    return candidates
  }

  private static func extractPathComponents(
    from fileDict: [String: BencodeValue],
    fallbackIndex: Int
  ) -> [String] {
    cleanedPathComponents(from: fileDict["path.utf-8"])
      ?? cleanedPathComponents(from: fileDict["path"])
      ?? ["File \(fallbackIndex + 1)"]
  }

  private struct V2TreeFrame {
    var entries: [(key: String, value: BencodeValue)]
    let prefix: [String]
  }

  private static func sortedEntries(
    in dictionary: [String: BencodeValue]
  ) -> [(key: String, value: BencodeValue)] {
    dictionary
      .map { (key: $0.key, value: $0.value) }
      .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
  }

  private static func isValidPathComponent(_ component: String) -> Bool {
    guard !component.isEmpty,
      component != ".",
      component != "..",
      !component.contains("/"),
      !component.contains("\0")
    else {
      return false
    }
    return true
  }

  private static func extractV2FileTree(
    from value: BencodeValue, validating: Bool
  ) throws -> (files: [TorrentParsedFile], totalSize: Int64, isComplete: Bool) {
    guard case .dictionary(let rootTree) = value else {
      return ([], 0, false)
    }

    var stack: [V2TreeFrame] = [
      V2TreeFrame(
        entries: Array(sortedEntries(in: rootTree).reversed()),
        prefix: []
      )
    ]
    var extracted: [TorrentParsedFile] = []
    var sum: Int64 = 0

    // `BencodeDecoder` already strictly bounds container nesting at `maxDepth`.
    while var frame = stack.popLast() {
      guard let (key, childValue) = frame.entries.popLast() else {
        continue
      }
      if !frame.entries.isEmpty {
        stack.append(frame)
      }

      guard isValidPathComponent(key) else {
        if validating { throw ParseError.invalidBencode }
        return ([], 0, false)
      }
      guard case .dictionary(let childDict) = childValue else {
        if validating { throw ParseError.invalidBencode }
        return ([], 0, false)
      }

      let pathComponents = frame.prefix + [key]
      if let fileMetaValue = childDict[""] {
        guard childDict.count == 1, case .dictionary(let fileMeta) = fileMetaValue else {
          if validating { throw ParseError.invalidBencode }
          return ([], 0, false)
        }
        guard let rawLength = fileMeta["length"]?.intValue, rawLength >= 0 else {
          if validating { throw ParseError.invalidBencode }
          return ([], 0, false)
        }
        let attr = fileMeta["attr"]?.stringValue ?? ""
        let isPadding = attr.contains("p")
        if rawLength > 0 && !isPadding {
          guard case .bytes(let piecesRoot) = fileMeta["pieces root"],
            piecesRoot.count == 32
          else {
            if validating { throw ParseError.invalidBencode }
            return ([], 0, false)
          }
        }
        sum = sum.saturatingAdding(rawLength)
        extracted.append(
          TorrentParsedFile(
            index: extracted.count,
            pathComponents: pathComponents,
            length: rawLength,
            isPadding: isPadding
          )
        )
      } else {
        let childEntries = sortedEntries(in: childDict)
        if validating && childEntries.isEmpty { throw ParseError.invalidBencode }
        if !childEntries.isEmpty {
          stack.append(
            V2TreeFrame(
              entries: Array(childEntries.reversed()),
              prefix: pathComponents
            )
          )
        }
      }
    }

    guard !extracted.isEmpty else {
      return ([], 0, false)
    }
    return (extracted, sum, true)
  }
}

extension Int64 {
  /// Returns the sum of `self` and `rhs`, clamping at `Int64.max` or `Int64.min` on overflow.
  public func saturatingAdding(_ rhs: Int64) -> Int64 {
    let (sum, overflow) = addingReportingOverflow(rhs)
    if overflow {
      return rhs >= 0 ? Int64.max : Int64.min
    }
    return sum
  }
}

private enum BencodeValue {
  case integer(Int64)
  case bytes(Data)
  case list([BencodeValue])
  case dictionary([String: BencodeValue])

  var intValue: Int64? {
    if case .integer(let v) = self { return v }
    return nil
  }

  var stringValue: String? {
    if case .bytes(let d) = self {
      return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }
    return nil
  }
}

private struct BencodeDecoder {
  let data: Data
  var index: Data.Index
  let endIndex: Data.Index
  let maxDepth: Int
  private(set) var infoRawRange: Range<Data.Index>?

  init(data: Data, maxDepth: Int = TorrentFileParser.maxBencodeDepth) {
    self.data = data
    self.index = data.startIndex
    self.endIndex = data.endIndex
    self.maxDepth = max(1, maxDepth)
  }

  mutating func decodeValue(depth: Int = 0) throws -> BencodeValue {
    guard index < endIndex else {
      throw TorrentFileParser.ParseError.invalidBencode
    }

    switch data[index] {
    case UInt8(ascii: "i"):
      return try decodeInteger()
    case UInt8(ascii: "l"):
      return try decodeList(depth: depth)
    case UInt8(ascii: "d"):
      return try decodeDictionary(depth: depth)
    case UInt8(ascii: "0")...UInt8(ascii: "9"):
      return try .bytes(decodeBytes())
    default:
      throw TorrentFileParser.ParseError.invalidBencode
    }
  }

  private mutating func decodeInteger() throws -> BencodeValue {
    index += 1  // skip 'i'
    let start = index
    while index < endIndex && data[index] != UInt8(ascii: "e") {
      index += 1
    }
    guard index < endIndex else { throw TorrentFileParser.ParseError.invalidBencode }
    let slice = data[start..<index]
    index += 1  // skip 'e'

    guard !slice.isEmpty,
      let str = String(data: slice, encoding: .ascii),
      let value = Int64(str)
    else {
      throw TorrentFileParser.ParseError.invalidBencode
    }
    return .integer(value)
  }

  private mutating func decodeBytes() throws -> Data {
    let start = index
    while index < endIndex && data[index] != UInt8(ascii: ":") {
      index += 1
    }
    guard index < endIndex else { throw TorrentFileParser.ParseError.invalidBencode }
    let lenSlice = data[start..<index]
    index += 1  // skip ':'

    guard !lenSlice.isEmpty,
      lenSlice.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
      let lenStr = String(data: lenSlice, encoding: .ascii),
      let length = Int(lenStr),
      length >= 0,
      // Check remaining bytes via subtraction so large lengths cannot overflow `index + length`.
      length <= endIndex - index
    else {
      throw TorrentFileParser.ParseError.invalidBencode
    }

    let sliceEnd = index + length
    let slice = data[index..<sliceEnd]
    index = sliceEnd
    return slice
  }

  private mutating func decodeList(depth: Int) throws -> BencodeValue {
    guard depth < maxDepth else {
      throw TorrentFileParser.ParseError.invalidBencode
    }
    index += 1  // skip 'l'
    var items: [BencodeValue] = []
    while index < endIndex && data[index] != UInt8(ascii: "e") {
      items.append(try decodeValue(depth: depth + 1))
    }
    guard index < endIndex else { throw TorrentFileParser.ParseError.invalidBencode }
    index += 1  // skip 'e'
    return .list(items)
  }

  private mutating func decodeDictionary(depth: Int) throws -> BencodeValue {
    guard depth < maxDepth else {
      throw TorrentFileParser.ParseError.invalidBencode
    }
    index += 1  // skip 'd'
    var dict: [String: BencodeValue] = [:]
    while index < endIndex && data[index] != UInt8(ascii: "e") {
      let keyData = try decodeBytes()
      let key =
        String(data: keyData, encoding: .utf8)
        ?? String(data: keyData, encoding: .isoLatin1)
        ?? ""
      let valueStart = index
      let value = try decodeValue(depth: depth + 1)
      if depth == 0 && key == "info" {
        infoRawRange = valueStart..<index
      }
      dict[key] = value
    }
    guard index < endIndex else { throw TorrentFileParser.ParseError.invalidBencode }
    index += 1  // skip 'e'
    return .dictionary(dict)
  }
}
