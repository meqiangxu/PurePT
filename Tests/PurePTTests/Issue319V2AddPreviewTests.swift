import CryptoKit
import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

@Suite("Issue #319 - Pure v2 Add Preview and Disk Space Warnings")
struct Issue319V2AddPreviewTests {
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

  private static func makeExampleV2Fixture() -> Data {
    let rootA = Data(SHA256.hash(data: Data(repeating: UInt8(ascii: "A"), count: 16_384)))
    let rootB = Data(SHA256.hash(data: Data(repeating: UInt8(ascii: "B"), count: 16_384)))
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
    return bencodeDict([
      (
        "info",
        bencodeDict([
          ("file tree", fileTree),
          ("meta version", bencodeInt(2)),
          ("name", bencodeString("Example")),
          ("piece length", bencodeInt(16_384)),
        ])
      ),
      ("piece layers", bencodeDict([])),
    ])
  }

  @Test("Add preview loads pure v2 paths, updates selected size, and triggers space warning")
  func testPureV2AddPreviewSelectionAndSpaceWarning() async throws {
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("issue319-\(UUID().uuidString).torrent")
    try Self.makeExampleV2Fixture().write(to: tempURL)
    defer { try? FileManager.default.removeItem(at: tempURL) }

    let bundle = try await ParsedTorrentFileLoader.load(url: tempURL)
    let meta = bundle.metadata

    #expect(meta.hasKnownFileLayout)
    #expect(meta.totalSize == 32_768)
    #expect(meta.fileCount == 2)
    #expect(meta.files.map(\.relativePath) == ["Example/A.bin", "Example/B.bin"])
    #expect(bundle.selectedFileIndices == Set([0, 1]))
    #expect(bundle.fileSizesByIndex == [0: 16_384, 1: 16_384])

    // Full selection: 32 KiB required.
    let fullSelected = TorrentFileTreeBuilder.selectedSizeBytes(
      for: meta.files,
      selectedIndices: bundle.selectedFileIndices
    )
    #expect(fullSelected == 32_768)

    let tightDisk = FreeSpaceResult(path: "/downloads", sizeBytes: 20_000)
    let fullWarning = AddTorrentSheetPolicy.insufficientSpaceWarning(
      requiredBytes: fullSelected,
      freeSpace: tightDisk
    )
    #expect(fullWarning?.required == 32_768)
    #expect(fullWarning?.available == 20_000)
    #expect(fullWarning?.shortfall == 12_768)

    // Deselect A.bin: 16 KiB required, fits in 20,000 bytes.
    let partialIndices: Set<Int> = [1]
    let partialSelected = TorrentFileTreeBuilder.selectedSizeBytes(
      for: meta.files,
      selectedIndices: partialIndices
    )
    #expect(partialSelected == 16_384)

    let partialWarning = AddTorrentSheetPolicy.insufficientSpaceWarning(
      requiredBytes: partialSelected,
      freeSpace: tightDisk
    )
    #expect(partialWarning == nil)
  }

  @Test("Incomplete layout summary does not masquerade as zero-byte download")
  func testIncompleteLayoutSummaryText() {
    let incomplete = TorrentFileMetadata(
      sourceURL: nil,
      name: "IncompleteV2",
      totalSize: 0,
      fileCount: 0,
      files: [],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: true,
      torrentFileBytes: 100,
      metainfoBase64: "",
      infoHash: String(repeating: "a", count: 64),
      hasKnownFileLayout: false
    )

    L10n.withLanguageMode(.english) {
      #expect(AddTorrentSheetPolicy.metadataSizeSummary(for: incomplete) == "Unknown size")
      #expect(
        AddTorrentSheetPolicy.metadataFileCountSummary(for: incomplete)
          == "File layout unavailable"
      )
    }

    let knownZero = TorrentFileMetadata(
      sourceURL: nil,
      name: "empty.txt",
      totalSize: 0,
      fileCount: 1,
      files: [TorrentParsedFile(index: 0, pathComponents: ["empty.txt"], length: 0)],
      announceURL: nil,
      trackerHost: nil,
      isPrivate: false,
      torrentFileBytes: 100,
      metainfoBase64: "",
      infoHash: String(repeating: "b", count: 64),
      hasKnownFileLayout: true
    )

    L10n.withLanguageMode(.english) {
      #expect(AddTorrentSheetPolicy.metadataSizeSummary(for: knownZero) == Formatters.bytes(0))
      #expect(AddTorrentSheetPolicy.metadataFileCountSummary(for: knownZero) == "1 file")
    }
  }
}
