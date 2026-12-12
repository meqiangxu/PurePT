import Foundation

struct TorrentParsedFile: Identifiable, Hashable, Sendable {
  let index: Int
  let pathComponents: [String]
  let length: Int64

  var id: Int { index }

  var relativePath: String {
    pathComponents.joined(separator: "/")
  }

  var fileName: String {
    pathComponents.last ?? relativePath
  }
}

struct TorrentFileMetadata: Hashable, Sendable {
  let sourceURL: URL?
  let name: String
  let totalSize: Int64
  let fileCount: Int
  let files: [TorrentParsedFile]
  let announceURL: String?
  let trackerHost: String?
  let isPrivate: Bool
  let torrentFileBytes: Int64
  let metainfoBase64: String
}

enum TorrentFileParser {
  enum ParseError: LocalizedError {
    case unreadableFile(String)
    case invalidBencode

    var errorDescription: String? {
      switch self {
      case .unreadableFile(let msg):
        return L10n.format("Could not read .torrent file: %@", msg)
      case .invalidBencode:
        return L10n.string("The selected file is not a valid BitTorrent (.torrent) file.")
      }
    }
  }

  static func parse(url: URL) throws -> TorrentFileMetadata {
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }

    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      throw ParseError.unreadableFile(error.localizedDescription)
    }

    return try parse(data: data, sourceURL: url)
  }

  static func parse(data: Data, sourceURL: URL? = nil) throws -> TorrentFileMetadata {
    var parser = BencodeDecoder(data: data)
    guard case .dictionary(let root) = try parser.decodeValue() else {
      throw ParseError.invalidBencode
    }

    let announce = root["announce"]?.stringValue
    let trackerHost: String? = {
      guard let announce, let url = URL(string: announce) else { return nil }
      return url.host
    }()

    let fallbackName = sourceURL?.deletingPathExtension().lastPathComponent ?? "Untitled Torrent"

    guard case .dictionary(let info) = root["info"] else {
      throw ParseError.invalidBencode
    }

    let name =
      info["name.utf-8"]?.stringValue
      ?? info["name"]?.stringValue
      ?? fallbackName

    let isPrivate = (info["private"]?.intValue ?? 0) == 1

    let totalSize: Int64
    let parsedFiles: [TorrentParsedFile]
    if let singleLength = info["length"]?.intValue {
      let safeLength = max(0, singleLength)
      totalSize = safeLength
      parsedFiles = [
        TorrentParsedFile(index: 0, pathComponents: [name], length: safeLength)
      ]
    } else if case .list(let files) = info["files"] {
      var sum: Int64 = 0
      var extracted: [TorrentParsedFile] = []
      extracted.reserveCapacity(files.count)
      for (idx, item) in files.enumerated() {
        guard case .dictionary(let fileDict) = item else {
          throw ParseError.invalidBencode
        }
        let safeLength = max(0, fileDict["length"]?.intValue ?? 0)
        sum += safeLength
        let components = extractPathComponents(from: fileDict, fallbackIndex: idx)
        extracted.append(
          TorrentParsedFile(index: idx, pathComponents: components, length: safeLength)
        )
      }
      totalSize = sum
      parsedFiles = extracted
    } else {
      totalSize = 0
      parsedFiles = []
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
      metainfoBase64: data.base64EncodedString()
    )
  }

  private static func extractPathComponents(
    from fileDict: [String: BencodeValue],
    fallbackIndex: Int
  ) -> [String] {
    let rawList: [BencodeValue]?
    if case .list(let utf8Path) = fileDict["path.utf-8"] {
      rawList = utf8Path
    } else if case .list(let asciiPath) = fileDict["path"] {
      rawList = asciiPath
    } else {
      rawList = nil
    }

    if let rawList {
      let cleaned = rawList.compactMap { entry -> String? in
        guard let str = entry.stringValue else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : str
      }
      if !cleaned.isEmpty {
        return cleaned
      }
    }
    return ["File \(fallbackIndex + 1)"]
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
  let bytes: [UInt8]
  var index: Int = 0

  init(data: Data) {
    self.bytes = Array(data)
  }

  mutating func decodeValue() throws -> BencodeValue {
    guard index < bytes.count else {
      throw TorrentFileParser.ParseError.invalidBencode
    }

    switch bytes[index] {
    case UInt8(ascii: "i"):
      return try decodeInteger()
    case UInt8(ascii: "l"):
      return try decodeList()
    case UInt8(ascii: "d"):
      return try decodeDictionary()
    case UInt8(ascii: "0")...UInt8(ascii: "9"):
      return try .bytes(decodeBytes())
    default:
      throw TorrentFileParser.ParseError.invalidBencode
    }
  }

  private mutating func decodeInteger() throws -> BencodeValue {
    index += 1  // skip 'i'
    let start = index
    while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
      index += 1
    }
    guard index < bytes.count else { throw TorrentFileParser.ParseError.invalidBencode }
    let slice = bytes[start..<index]
    index += 1  // skip 'e'

    guard let str = String(bytes: slice, encoding: .ascii), let value = Int64(str) else {
      throw TorrentFileParser.ParseError.invalidBencode
    }
    return .integer(value)
  }

  private mutating func decodeBytes() throws -> Data {
    let start = index
    while index < bytes.count && bytes[index] != UInt8(ascii: ":") {
      index += 1
    }
    guard index < bytes.count else { throw TorrentFileParser.ParseError.invalidBencode }
    let lenSlice = bytes[start..<index]
    index += 1  // skip ':'

    guard let lenStr = String(bytes: lenSlice, encoding: .ascii),
      let length = Int(lenStr),
      length >= 0,
      index + length <= bytes.count
    else {
      throw TorrentFileParser.ParseError.invalidBencode
    }

    let data = Data(bytes[index..<(index + length)])
    index += length
    return data
  }

  private mutating func decodeList() throws -> BencodeValue {
    index += 1  // skip 'l'
    var items: [BencodeValue] = []
    while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
      items.append(try decodeValue())
    }
    guard index < bytes.count else { throw TorrentFileParser.ParseError.invalidBencode }
    index += 1  // skip 'e'
    return .list(items)
  }

  private mutating func decodeDictionary() throws -> BencodeValue {
    index += 1  // skip 'd'
    var dict: [String: BencodeValue] = [:]
    while index < bytes.count && bytes[index] != UInt8(ascii: "e") {
      let keyData = try decodeBytes()
      let key =
        String(data: keyData, encoding: .utf8) ?? String(data: keyData, encoding: .isoLatin1) ?? ""
      let value = try decodeValue()
      dict[key] = value
    }
    guard index < bytes.count else { throw TorrentFileParser.ParseError.invalidBencode }
    index += 1  // skip 'e'
    return .dictionary(dict)
  }
}
