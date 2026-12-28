import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #319 - Pure BitTorrent v2 File Tree Parsing")
struct Issue319V2FileTreeTests {
  // MARK: - Minimal Bencode Helpers

  private static func bencodeString(_ string: String) -> Data {
    let utf8 = Data(string.utf8)
    var out = Data("\(utf8.count):".utf8)
    out.append(utf8)
    return out
  }

  private static func bencodeBytes(_ bytes: Data) -> Data {
    var out = Data("\(bytes.count):".utf8)
    out.append(bytes)
    return out
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func bencodeDict(_ entries: [(String, Data)]) -> Data {
    var out = Data("d".utf8)
    for (key, value) in entries {
      out.append(bencodeString(key))
      out.append(value)
    }
    out.append(Data("e".utf8))
    return out
  }

  private static func bencodeList(_ items: [Data]) -> Data {
    var out = Data("l".utf8)
    for item in items {
      out.append(item)
    }
    out.append(Data("e".utf8))
    return out
  }

  private static func sha256Data(repeatedByte byte: UInt8, count: Int) -> Data {
    let digest = SHA256.hash(data: Data(repeating: byte, count: count))
    return Data(digest)
  }

  private static func makeExampleV2Fixture() -> Data {
    let rootA = sha256Data(repeatedByte: UInt8(ascii: "A"), count: 16_384)
    let rootB = sha256Data(repeatedByte: UInt8(ascii: "B"), count: 16_384)
    let fileTree = bencodeDict([
      (
        "Example",
        bencodeDict([
          (
            "A.bin",
            bencodeDict([
              (
                "",
                bencodeDict([
                  ("length", bencodeInt(16_384)),
                  ("pieces root", bencodeBytes(rootA)),
                ])
              )
            ])
          ),
          (
            "B.bin",
            bencodeDict([
              (
                "",
                bencodeDict([
                  ("length", bencodeInt(16_384)),
                  ("pieces root", bencodeBytes(rootB)),
                ])
              )
            ])
          ),
        ])
      )
    ])
    let info = bencodeDict([
      ("file tree", fileTree),
      ("meta version", bencodeInt(2)),
      ("name", bencodeString("Example")),
      ("piece length", bencodeInt(16_384)),
    ])
    return bencodeDict([
      ("info", info),
      ("piece layers", bencodeDict([])),
    ])
  }

  // MARK: - Valid Pure v2, Hybrid, and v1

  @Test("Pure v2 reproduction fixture extracts both files, 32 KiB total, and SHA-256 hash")
  func testPureV2ReproductionFixture() throws {
    let metadata = try TorrentFileParser.parse(data: Self.makeExampleV2Fixture())

    #expect(metadata.name == "Example")
    #expect(metadata.hasKnownFileLayout)
    #expect(metadata.filePathsIncludeRoot)
    #expect(metadata.infoHash?.count == 64)
    #expect(metadata.fileCount == 2)
    #expect(metadata.totalSize == 32_768)
    #expect(metadata.files.map(\.index) == [0, 1])
    #expect(metadata.files.map(\.relativePath) == ["Example/A.bin", "Example/B.bin"])
    #expect(metadata.files.map(\.length) == [16_384, 16_384])
    #expect(metadata.files.allSatisfy { !$0.isPadding })
  }

  @Test("Single-file pure v2 torrent parses path and size")
  func testPureV2SingleFile() throws {
    let root = Self.sha256Data(repeatedByte: 0x42, count: 16_384)
    let fileTree = Self.bencodeDict([
      (
        "movie.mkv",
        Self.bencodeDict([
          (
            "",
            Self.bencodeDict([
              ("length", Self.bencodeInt(16_384)),
              ("pieces root", Self.bencodeBytes(root)),
            ])
          )
        ])
      )
    ])
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", fileTree),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("movie.mkv")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      ),
      ("piece layers", Self.bencodeDict([])),
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(metadata.hasKnownFileLayout)
    #expect(metadata.fileCount == 1)
    #expect(metadata.totalSize == 16_384)
    #expect(metadata.files.first?.pathComponents == ["movie.mkv"])
    #expect(metadata.files.first?.index == 0)
  }

  @Test("Nested pure v2 tree traverses in deterministic UTF-8 byte order")
  func testPureV2NestedDeterministicOrder() throws {
    let root = Self.sha256Data(repeatedByte: 0x11, count: 1_024)
    func leaf(_ length: Int64) -> Data {
      Self.bencodeDict([
        (
          "",
          Self.bencodeDict([
            ("length", Self.bencodeInt(length)),
            ("pieces root", Self.bencodeBytes(root)),
          ])
        )
      ])
    }

    // Intentionally encode keys out of order to verify deterministic sorting.
    let fileTree = Self.bencodeDict([
      (
        "Root",
        Self.bencodeDict([
          ("z.txt", leaf(30)),
          (
            "dir",
            Self.bencodeDict([
              ("b.bin", leaf(20)),
              ("a.bin", leaf(10)),
            ])
          ),
          ("A.txt", leaf(5)),
        ])
      )
    ])
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", fileTree),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Root")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      ),
      ("piece layers", Self.bencodeDict([])),
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(metadata.hasKnownFileLayout)
    #expect(metadata.fileCount == 4)
    #expect(metadata.totalSize == 65)
    #expect(
      metadata.files.map(\.relativePath) == [
        "Root/A.txt",
        "Root/dir/a.bin",
        "Root/dir/b.bin",
        "Root/z.txt",
      ]
    )
    #expect(metadata.files.map(\.index) == [0, 1, 2, 3])
  }

  @Test("Pure v2 genuine zero-byte file and padding file stay marked as known layouts")
  func testPureV2ZeroByteAndPadding() throws {
    let fileTree = Self.bencodeDict([
      (
        "Bundle",
        Self.bencodeDict([
          (
            "empty.txt",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(0))
                ])
              )
            ])
          ),
          (
            ".pad",
            Self.bencodeDict([
              (
                "16384",
                Self.bencodeDict([
                  (
                    "",
                    Self.bencodeDict([
                      ("attr", Self.bencodeString("p")),
                      ("length", Self.bencodeInt(16_384)),
                    ])
                  )
                ])
              )
            ])
          ),
        ])
      )
    ])
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", fileTree),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Bundle")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      ),
      ("piece layers", Self.bencodeDict([])),
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(metadata.hasKnownFileLayout)
    #expect(metadata.fileCount == 2)
    #expect(metadata.totalSize == 16_384)
    #expect(metadata.files[0].relativePath == "Bundle/.pad/16384")
    #expect(metadata.files[0].isPadding)
    #expect(metadata.files[1].relativePath == "Bundle/empty.txt")
    #expect(metadata.files[1].length == 0)
    #expect(!metadata.files[1].isPadding)
  }

  @Test("Pure v2 saturates overflowing Int64 totals")
  func testPureV2OverflowSaturates() throws {
    let root = Self.sha256Data(repeatedByte: 0x05, count: 16)
    func leaf(_ length: Int64) -> Data {
      Self.bencodeDict([
        (
          "",
          Self.bencodeDict([
            ("length", Self.bencodeInt(length)),
            ("pieces root", Self.bencodeBytes(root)),
          ])
        )
      ])
    }
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          (
            "file tree",
            Self.bencodeDict([
              ("big1.bin", leaf(Int64.max - 10)),
              ("big2.bin", leaf(1_000)),
            ])
          ),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Huge")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      ),
      ("piece layers", Self.bencodeDict([])),
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(metadata.hasKnownFileLayout)
    #expect(metadata.totalSize == Int64.max)
  }

  @Test("Hybrid torrent prefers v1 files and avoids double counting")
  func testHybridTorrentNoDoubleCounting() throws {
    let root = Self.sha256Data(repeatedByte: 0xAA, count: 16)
    let v1Files = Self.bencodeList([
      Self.bencodeDict([
        ("length", Self.bencodeInt(1_024)),
        ("path", Self.bencodeList([Self.bencodeString("v1.bin")])),
      ])
    ])
    let fileTree = Self.bencodeDict([
      (
        "Hybrid",
        Self.bencodeDict([
          (
            "v1.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(1_024)),
                  ("pieces root", Self.bencodeBytes(root)),
                ])
              )
            ])
          )
        ])
      )
    ])
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", fileTree),
          ("files", v1Files),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Hybrid")),
          ("piece length", Self.bencodeInt(16_384)),
          ("pieces", Self.bencodeBytes(Data(repeating: 0, count: 20))),
        ])
      )
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(metadata.hasKnownFileLayout)
    #expect(!metadata.filePathsIncludeRoot)
    #expect(metadata.infoHash?.count == 40)
    #expect(metadata.fileCount == 1)
    #expect(metadata.totalSize == 1_024)
    #expect(metadata.files.map(\.relativePath) == ["v1.bin"])
  }

  // MARK: - Incomplete & Unsupported Layouts

  @Test("Incomplete or unsupported layouts set hasKnownFileLayout to false")
  func testIncompleteAndUnsupportedLayouts() throws {
    let cases: [(String, Data)] = [
      (
        "missing file tree",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("NoTree")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "empty file tree",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              ("file tree", Self.bencodeDict([])),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("EmptyTree")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "non-dict file tree",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              ("file tree", Self.bencodeInt(1)),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("BadTree")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "missing length",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  ("a.bin", Self.bencodeDict([("", Self.bencodeDict([]))]))
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("NoLen")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "negative length",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  (
                    "a.bin",
                    Self.bencodeDict([("", Self.bencodeDict([("length", Self.bencodeInt(-1))]))])
                  )
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("NegLen")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "missing pieces root for non-empty file",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  (
                    "a.bin",
                    Self.bencodeDict([
                      ("", Self.bencodeDict([("length", Self.bencodeInt(100))]))
                    ])
                  )
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("NoRoot")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "wrong-size pieces root",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  (
                    "a.bin",
                    Self.bencodeDict([
                      (
                        "",
                        Self.bencodeDict([
                          ("length", Self.bencodeInt(100)),
                          ("pieces root", Self.bencodeBytes(Data(repeating: 1, count: 16))),
                        ])
                      )
                    ])
                  )
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("ShortRoot")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "file node with sibling key",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  (
                    "a.bin",
                    Self.bencodeDict([
                      ("", Self.bencodeDict([("length", Self.bencodeInt(0))])),
                      ("extra", Self.bencodeDict([])),
                    ])
                  )
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("SiblingKey")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "invalid traversal path component",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              (
                "file tree",
                Self.bencodeDict([
                  (
                    "..",
                    Self.bencodeDict([("", Self.bencodeDict([("length", Self.bencodeInt(0))]))])
                  )
                ])
              ),
              ("meta version", Self.bencodeInt(2)),
              ("name", Self.bencodeString("BadPath")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
      (
        "unsupported meta version 3",
        Self.bencodeDict([
          (
            "info",
            Self.bencodeDict([
              ("meta version", Self.bencodeInt(3)),
              ("name", Self.bencodeString("Future")),
              ("piece length", Self.bencodeInt(16_384)),
            ])
          )
        ])
      ),
    ]

    for (label, data) in cases {
      let metadata = try TorrentFileParser.parse(data: data)
      #expect(!metadata.hasKnownFileLayout, "Expected incomplete layout for \(label)")
    }
  }

  @Test("Mixed valid and invalid sibling entries fail closed without partial files")
  func testMixedValidAndInvalidV2EntriesReturnEmpty() throws {
    let root = Self.sha256Data(repeatedByte: 0x22, count: 16)
    let fileTree = Self.bencodeDict([
      (
        "Example",
        Self.bencodeDict([
          (
            "A.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(16_384)),
                  ("pieces root", Self.bencodeBytes(root)),
                ])
              )
            ])
          ),
          (
            "B.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(16_384))
                ])
              )
            ])
          ),
        ])
      )
    ])
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", fileTree),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Example")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      )
    ])

    let metadata = try TorrentFileParser.parse(data: data)
    #expect(!metadata.hasKnownFileLayout)
    #expect(!metadata.filePathsIncludeRoot)
    #expect(metadata.files.isEmpty)
    #expect(metadata.fileCount == 0)
    #expect(metadata.totalSize == 0)
  }

  @Test("qBittorrent maps multi-file pure v2 unwanted IDs without double-prepending root")
  func testQBitMapsPureV2UnwantedFileIDsWithoutDoubleRoot() throws {
    let metadata = try TorrentFileParser.parse(data: Self.makeExampleV2Fixture())
    let daemonFiles = [
      QBittorrentFileDTO(index: 0, name: "Example/A.bin", size: 16_384, progress: 0, priority: 1),
      QBittorrentFileDTO(index: 1, name: "Example/B.bin", size: 16_384, progress: 0, priority: 1),
    ]

    let mapped = try QBittorrentBackend.mapParsedUnwantedFileIDs(
      metadata: metadata,
      unwantedIndices: [0],
      daemonFiles: daemonFiles
    )
    #expect(mapped == [0])
  }

  @Test("BencodeDecoder rejects deeply nested pure v2 file trees beyond maxDepth")
  func testPureV2BencodeMaxDepthRejection() throws {
    var current = Self.bencodeDict([
      (
        "",
        Self.bencodeDict([
          ("length", Self.bencodeInt(0))
        ])
      )
    ])
    for i in (0..<6).reversed() {
      current = Self.bencodeDict([("d\(i)", current)])
    }
    let data = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("file tree", current),
          ("meta version", Self.bencodeInt(2)),
          ("name", Self.bencodeString("Deep")),
          ("piece length", Self.bencodeInt(16_384)),
        ])
      )
    ])

    let parsed = try TorrentFileParser.parse(data: data, maxDepth: 20)
    #expect(parsed.hasKnownFileLayout)
    #expect(parsed.fileCount == 1)

    #expect(throws: TorrentFileParser.ParseError.invalidBencode) {
      try TorrentFileParser.parse(data: data, maxDepth: 4)
    }
  }
}
