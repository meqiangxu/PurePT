import CryptoKit
import Foundation

enum BencodeNode: Sendable {
  case integer(Int64)
  case bytes(Data)
  case string(String)
  case list([BencodeNode])
  case dictionary([String: BencodeNode])

  func encoded() -> Data {
    var data = Data()
    appendEncoded(to: &data)
    return data
  }

  private func appendEncoded(to buffer: inout Data) {
    switch self {
    case .integer(let value):
      buffer.append(contentsOf: "i\(value)e".utf8)
    case .bytes(let bytes):
      buffer.append(contentsOf: "\(bytes.count):".utf8)
      buffer.append(bytes)
    case .string(let text):
      let utf8 = Data(text.utf8)
      buffer.append(contentsOf: "\(utf8.count):".utf8)
      buffer.append(utf8)
    case .list(let items):
      buffer.append(contentsOf: "l".utf8)
      for item in items {
        item.appendEncoded(to: &buffer)
      }
      buffer.append(contentsOf: "e".utf8)
    case .dictionary(let dict):
      buffer.append(contentsOf: "d".utf8)
      let sortedEntries = dict.sorted {
        $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
      }
      for (key, value) in sortedEntries {
        BencodeNode.string(key).appendEncoded(to: &buffer)
        value.appendEncoded(to: &buffer)
      }
      buffer.append(contentsOf: "e".utf8)
    }
  }
}

struct SyntheticTorrentFileSpec: Sendable {
  let pathComponents: [String]
  let content: Data
}

struct SyntheticTorrentFixture: Sendable {
  let name: String
  let announceURL: String
  let rawPasskey: String
  let pieceLength: Int
  let pieceCount: Int
  let files: [SyntheticTorrentFileSpec]
  let torrentData: Data

  var metainfoBase64: String {
    torrentData.base64EncodedString()
  }

  func writePayloadFiles(into baseDirectory: URL) throws -> [URL] {
    let rootURL = baseDirectory.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

    var writtenURLs: [URL] = []
    writtenURLs.reserveCapacity(files.count)

    for spec in files {
      var fileURL = rootURL
      for component in spec.pathComponents {
        fileURL.appendPathComponent(component, isDirectory: false)
      }
      try FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try spec.content.write(to: fileURL, options: .atomic)
      writtenURLs.append(fileURL)
    }

    return writtenURLs
  }
}

enum TorrentFixtureBuilder {
  static func makePrivateMultiFileFixture(
    name: String = "PurePT.Integration.Pack",
    passkey: String = "supersecretptkey123456"
  ) -> SyntheticTorrentFixture {
    let rawPasskey = passkey
    let announceURL = "https://tracker.example.invalid/announce.php?passkey=\(rawPasskey)"
    let pieceLength = 16_384

    let fileSpecs = [
      SyntheticTorrentFileSpec(
        pathComponents: ["README.nfo"],
        content: deterministicData(byte: 0x41, count: 16_384)
      ),
      SyntheticTorrentFileSpec(
        pathComponents: ["Season 01", "Episode01.mkv"],
        content: deterministicData(byte: 0x42, count: 32_768)
      ),
      SyntheticTorrentFileSpec(
        pathComponents: ["Extras", "Sample.mkv"],
        content: deterministicData(byte: 0x43, count: 16_384)
      ),
    ]

    var combinedPayload = Data()
    combinedPayload.reserveCapacity(65_536)
    for spec in fileSpecs {
      combinedPayload.append(spec.content)
    }

    var pieceHashes = Data()
    var offset = 0
    var pieceCount = 0
    while offset < combinedPayload.count {
      let end = min(offset + pieceLength, combinedPayload.count)
      let slice = combinedPayload[offset..<end]
      let digest = Insecure.SHA1.hash(data: slice)
      pieceHashes.append(contentsOf: digest)
      offset = end
      pieceCount += 1
    }

    let bencodeFiles: [BencodeNode] = fileSpecs.map { spec in
      .dictionary([
        "length": .integer(Int64(spec.content.count)),
        "path": .list(spec.pathComponents.map(BencodeNode.string)),
      ])
    }

    let infoDict: BencodeNode = .dictionary([
      "files": .list(bencodeFiles),
      "name": .string(name),
      "piece length": .integer(Int64(pieceLength)),
      "pieces": .bytes(pieceHashes),
      "private": .integer(1),
    ])

    let rootDict: BencodeNode = .dictionary([
      "announce": .string(announceURL),
      "created by": .string("PurePT Integration Suite"),
      "info": infoDict,
    ])

    return SyntheticTorrentFixture(
      name: name,
      announceURL: announceURL,
      rawPasskey: rawPasskey,
      pieceLength: pieceLength,
      pieceCount: pieceCount,
      files: fileSpecs,
      torrentData: rootDict.encoded()
    )
  }

  /// Creates a private v1 fixture containing a BEP 47 padding file (`attr = "p"`):
  /// `A.bin` (8 KiB), `.pad/8192` (8 KiB, `attr=p`), `B.bin` (16 KiB), `C.bin` (16 KiB).
  static func makePrivatePaddedMultiFileFixture(
    name: String = "PurePT.Padded.Pack",
    passkey: String = "supersecretptkey123456"
  ) -> SyntheticTorrentFixture {
    let rawPasskey = passkey
    let announceURL = "https://tracker.example.invalid/announce.php?passkey=\(rawPasskey)"
    let pieceLength = 16_384

    let fileSpecs = [
      SyntheticTorrentFileSpec(
        pathComponents: ["A.bin"],
        content: deterministicData(byte: 0x41, count: 8_192)
      ),
      SyntheticTorrentFileSpec(
        pathComponents: [".pad", "8192"],
        content: Data(count: 8_192)
      ),
      SyntheticTorrentFileSpec(
        pathComponents: ["B.bin"],
        content: deterministicData(byte: 0x42, count: 16_384)
      ),
      SyntheticTorrentFileSpec(
        pathComponents: ["C.bin"],
        content: deterministicData(byte: 0x43, count: 16_384)
      ),
    ]

    var combinedPayload = Data()
    combinedPayload.reserveCapacity(49_152)
    for spec in fileSpecs {
      combinedPayload.append(spec.content)
    }

    var pieceHashes = Data()
    var offset = 0
    var pieceCount = 0
    while offset < combinedPayload.count {
      let end = min(offset + pieceLength, combinedPayload.count)
      let slice = combinedPayload[offset..<end]
      let digest = Insecure.SHA1.hash(data: slice)
      pieceHashes.append(contentsOf: digest)
      offset = end
      pieceCount += 1
    }

    let bencodeFiles: [BencodeNode] = fileSpecs.enumerated().map { idx, spec in
      var dict: [String: BencodeNode] = [
        "length": .integer(Int64(spec.content.count)),
        "path": .list(spec.pathComponents.map(BencodeNode.string)),
      ]
      if idx == 1 {
        dict["attr"] = .string("p")
      }
      return .dictionary(dict)
    }

    let infoDict: BencodeNode = .dictionary([
      "files": .list(bencodeFiles),
      "name": .string(name),
      "piece length": .integer(Int64(pieceLength)),
      "pieces": .bytes(pieceHashes),
      "private": .integer(1),
    ])

    let rootDict: BencodeNode = .dictionary([
      "announce": .string(announceURL),
      "created by": .string("PurePT Integration Suite"),
      "info": infoDict,
    ])

    return SyntheticTorrentFixture(
      name: name,
      announceURL: announceURL,
      rawPasskey: rawPasskey,
      pieceLength: pieceLength,
      pieceCount: pieceCount,
      files: fileSpecs,
      torrentData: rootDict.encoded()
    )
  }

  private static func deterministicData(byte: UInt8, count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { rawBuffer in
      guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
      for idx in 0..<count {
        ptr[idx] = byte &+ UInt8(idx & 0xFF)
      }
    }
    return data
  }
}
