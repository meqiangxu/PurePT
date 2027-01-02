import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #333 Torrent Quick Look Preview")
struct Issue333TorrentQuickLookPreviewTests {
  private static func bencodeString(_ string: String) -> Data {
    let bytes = Data(string.utf8)
    return Data("\(bytes.count):".utf8) + bytes
  }

  private static func bencodeBytes(_ bytes: Data) -> Data {
    Data("\(bytes.count):".utf8) + bytes
  }

  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func bencodeList(_ items: [Data]) -> Data {
    var data = Data("l".utf8)
    for item in items {
      data.append(item)
    }
    data.append(Data("e".utf8))
    return data
  }

  private static func bencodeDict(_ entries: [(String, Data)]) -> Data {
    let sorted = entries.sorted {
      $0.0.utf8.lexicographicallyPrecedes($1.0.utf8)
    }
    var data = Data("d".utf8)
    for (key, value) in sorted {
      data.append(bencodeString(key))
      data.append(value)
    }
    data.append(Data("e".utf8))
    return data
  }

  @Test("Benign v1 single-file private torrent renders expected metadata")
  func benignV1SingleFile() {
    let info = Self.bencodeDict([
      ("length", Self.bencodeInt(4096)),
      ("name", Self.bencodeString("ubuntu-sample.iso")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x11, count: 20))),
      ("private", Self.bencodeInt(1)),
    ])
    let root = Self.bencodeDict([
      ("announce", Self.bencodeString("https://Tracker.Example.org:8443/announce")),
      ("info", info),
    ])

    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.status == .ready)
    #expect(preview.formatVersion == .v1)
    #expect(preview.name == "ubuntu-sample.iso")
    #expect(preview.totalSizeBytes == 4096)
    #expect(preview.payloadSizeBytes == 4096)
    #expect(preview.paddingFileCount == 0)
    #expect(preview.fileCount == 1)
    #expect(preview.privateFlag == true)
    #expect(preview.trackerHosts == ["tracker.example.org"])
    #expect(preview.fileTreeRows.count == 1)
    #expect(preview.fileTreeRows.first?.name == "ubuntu-sample.iso")
    #expect(preview.omittedFileCount == 0)
    #expect(preview.truncatedByDepth == false)

    let html = TorrentQuickLookPreviewBuilder.renderHTML(for: preview)
    #expect(html.contains("default-src &#39;none&#39;") || html.contains("default-src 'none'"))
    #expect(html.contains("ubuntu-sample.iso"))
    #expect(html.contains("tracker.example.org"))
    #expect(!html.contains("https://"))
    #expect(!html.contains("/announce"))
  }

  @Test("Benign v1 multi-file explicit public torrent builds nested tree")
  func benignV1MultiFileExplicitPublic() {
    let file1 = Self.bencodeDict([
      ("length", Self.bencodeInt(1024)),
      ("path", Self.bencodeList([Self.bencodeString("Season 1"), Self.bencodeString("ep01.mkv")])),
    ])
    let file2 = Self.bencodeDict([
      ("length", Self.bencodeInt(2048)),
      ("path", Self.bencodeList([Self.bencodeString("Season 1"), Self.bencodeString("ep02.mkv")])),
    ])
    let info = Self.bencodeDict([
      ("files", Self.bencodeList([file1, file2])),
      ("name", Self.bencodeString("Demo Show")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x22, count: 20))),
      ("private", Self.bencodeInt(0)),
    ])
    let root = Self.bencodeDict([("info", info)])

    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.status == .ready)
    #expect(preview.formatVersion == .v1)
    #expect(preview.totalSizeBytes == 3072)
    #expect(preview.fileCount == 2)
    #expect(preview.privateFlag == false)
    #expect(preview.fileTreeRows.count == 3)
    #expect(preview.fileTreeRows[0].isDirectory == true)
    #expect(preview.fileTreeRows[0].name == "Season 1")
    #expect(preview.fileTreeRows[0].sizeBytes == 3072)
    #expect(preview.fileTreeRows[1].depth == 1)
    #expect(preview.fileTreeRows[2].depth == 1)
  }

  @Test("Pure v2 torrent with BEP 52 file tree and padding file is parsed cleanly")
  func pureV2WithPaddingFile() {
    let dataFileMeta = Self.bencodeDict([
      ("length", Self.bencodeInt(2048)),
      ("pieces root", Self.bencodeBytes(Data(repeating: 0xAB, count: 32))),
    ])
    let padFileMeta = Self.bencodeDict([
      ("attr", Self.bencodeString("p")),
      ("length", Self.bencodeInt(512)),
    ])
    let fileTree = Self.bencodeDict([
      (
        "release",
        Self.bencodeDict([
          ("data.bin", Self.bencodeDict([("", dataFileMeta)])),
          (".pad", Self.bencodeDict([("512", Self.bencodeDict([("", padFileMeta)]))])),
        ])
      )
    ])
    let info = Self.bencodeDict([
      ("file tree", fileTree),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("V2 Sample")),
      ("piece length", Self.bencodeInt(16_384)),
    ])
    let root = Self.bencodeDict([("info", info)])

    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.status == .ready)
    #expect(preview.formatVersion == .v2)
    #expect(preview.totalSizeBytes == 2560)
    #expect(preview.payloadSizeBytes == 2048)
    #expect(preview.paddingFileCount == 1)
    #expect(preview.fileCount == 2)
    #expect(preview.privateFlag == nil)
    #expect(preview.fileTreeRows.contains { $0.isPadding })

    let text = TorrentQuickLookPreviewBuilder.renderPlainText(for: preview)
    #expect(text.contains("Not specified"))
    #expect(text.contains("[padding]"))
  }

  @Test("Hybrid torrent reports hybrid format and distinguishes payload from padding")
  func hybridTorrentWithPadding() {
    let realFile = Self.bencodeDict([
      ("length", Self.bencodeInt(12_000)),
      ("path", Self.bencodeList([Self.bencodeString("album.flac")])),
    ])
    let padFile = Self.bencodeDict([
      ("attr", Self.bencodeString("p")),
      ("length", Self.bencodeInt(4_384)),
      ("path", Self.bencodeList([Self.bencodeString(".pad"), Self.bencodeString("4384")])),
    ])
    let info = Self.bencodeDict([
      ("files", Self.bencodeList([realFile, padFile])),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("Hybrid Album")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x33, count: 20))),
      ("private", Self.bencodeInt(2)),
    ])
    let root = Self.bencodeDict([("info", info)])

    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.status == .ready)
    #expect(preview.formatVersion == .hybrid)
    #expect(preview.totalSizeBytes == 16_384)
    #expect(preview.payloadSizeBytes == 12_000)
    #expect(preview.paddingFileCount == 1)
    #expect(preview.fileCount == 2)
    #expect(preview.privateFlag == nil)
  }

  @Test("Unsupported layout is distinguished from known zero-byte torrent")
  func unsupportedVsKnownZeroByte() {
    let unsupportedInfo = Self.bencodeDict([
      ("name", Self.bencodeString("Incomplete Meta"))
    ])
    let unsupportedData = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.invalid/announce")),
      ("info", unsupportedInfo),
    ])

    let unsupported = TorrentQuickLookPreviewBuilder.build(data: unsupportedData)
    #expect(unsupported.status == .unsupported)
    #expect(unsupported.totalSizeBytes == nil)
    #expect(unsupported.fileCount == nil)
    #expect(unsupported.trackerHosts == ["tracker.invalid"])
    let unsupportedText = TorrentQuickLookPreviewBuilder.renderPlainText(for: unsupported)
    #expect(unsupportedText.contains("Unavailable"))

    let zeroInfo = Self.bencodeDict([
      ("length", Self.bencodeInt(0)),
      ("name", Self.bencodeString("empty.txt")),
    ])
    let zeroData = Self.bencodeDict([("info", zeroInfo)])
    let zero = TorrentQuickLookPreviewBuilder.build(data: zeroData)
    #expect(zero.status == .ready)
    #expect(zero.totalSizeBytes == 0)
    #expect(zero.fileCount == 1)
  }

  @Test("Missing, oversized, and malformed inputs produce distinct statuses")
  func errorStatuses() {
    let missingURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-missing-\(UUID().uuidString).torrent")
    let missing = TorrentQuickLookPreviewBuilder.build(url: missingURL)
    #expect(missing.status == .missing)
    #expect(missing.totalSizeBytes == nil)
    #expect(missing.fileCount == nil)

    let malformed = TorrentQuickLookPreviewBuilder.build(data: Data("not-bencode".utf8))
    #expect(malformed.status == .malformed)

    let oversized = TorrentQuickLookPreviewBuilder.build(
      data: Data(repeating: 0x64, count: 64),
      maxBytes: 16
    )
    #expect(oversized.status == .tooLarge)
  }

  @Test("Deeply nested tree and large file list remain strictly bounded")
  func deeplyNestedAndManyFilesBounded() {
    var pathComponents: [Data] = []
    for idx in 0..<25 {
      pathComponents.append(Self.bencodeString("d\(idx)"))
    }
    pathComponents.append(Self.bencodeString("leaf.bin"))

    let deepFile = Self.bencodeDict([
      ("length", Self.bencodeInt(100)),
      ("path", Self.bencodeList(pathComponents)),
    ])
    let deepInfo = Self.bencodeDict([
      ("files", Self.bencodeList([deepFile])),
      ("name", Self.bencodeString("Deep")),
    ])
    let deepRoot = Self.bencodeDict([("info", deepInfo)])

    let deepPreview = TorrentQuickLookPreviewBuilder.build(
      data: deepRoot,
      maxTreeDepth: 5,
      maxTreeEntries: 50
    )
    #expect(deepPreview.status == .ready)
    #expect(deepPreview.truncatedByDepth == true)
    #expect(deepPreview.omittedFileCount == 1)
    #expect(deepPreview.fileTreeRows.count == 5)
    #expect(deepPreview.fileTreeRows.last?.isDepthTruncated == true)

    var manyFiles: [Data] = []
    for idx in 0..<25 {
      manyFiles.append(
        Self.bencodeDict([
          ("length", Self.bencodeInt(10)),
          ("path", Self.bencodeList([Self.bencodeString("file-\(idx).bin")])),
        ])
      )
    }
    let manyRoot = Self.bencodeDict([
      (
        "info",
        Self.bencodeDict([
          ("files", Self.bencodeList(manyFiles)), ("name", Self.bencodeString("Many")),
        ])
      )
    ])
    let manyPreview = TorrentQuickLookPreviewBuilder.build(
      data: manyRoot,
      maxTreeDepth: 5,
      maxTreeEntries: 10
    )
    #expect(manyPreview.fileTreeRows.count == 10)
    #expect(manyPreview.omittedFileCount == 15)
  }

  @Test("Secrets, full announce URLs, web seeds, and comments are never exposed")
  func redactsSecretsAndOmitsPrivateFields() {
    let secretPasskey = "DUMMY_PASSKEY_9f8e7d6c5b4a3210"
    let secretUserPass = "alice:supersecret"
    let secretToken = "tok_dummy_12345"
    let secretComment = "PRIVATE_UPLOADER_COMMENT_DO_NOT_SHOW"
    let secretWebSeed = "https://cdn.secret.example.com/private/payload"

    let info = Self.bencodeDict([
      ("length", Self.bencodeInt(512)),
      ("name", Self.bencodeString("Safe <script>alert(1)</script> & Co")),
    ])
    let secretURL =
      "https://\(secretUserPass)@tracker-a.example.net:9000/"
      + "\(secretPasskey)/announce?auth=\(secretToken)"
    let announceList = Self.bencodeList([
      Self.bencodeList([
        Self.bencodeString(secretURL),
        Self.bencodeString("https://tracker-a.example.net/backup/\(secretPasskey)"),
      ]),
      Self.bencodeList([
        Self.bencodeString("udp://TRACKER-B.EXAMPLE.ORG:6969/announce")
      ]),
    ])
    let root = Self.bencodeDict([
      ("announce-list", announceList),
      ("comment", Self.bencodeString(secretComment)),
      ("httpseeds", Self.bencodeList([Self.bencodeString(secretWebSeed)])),
      ("info", info),
      ("url-list", Self.bencodeList([Self.bencodeString(secretWebSeed)])),
    ])

    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.trackerHosts == ["tracker-a.example.net", "tracker-b.example.org"])

    let html = TorrentQuickLookPreviewBuilder.renderHTML(for: preview)
    let text = TorrentQuickLookPreviewBuilder.renderPlainText(for: preview)

    for forbidden in [
      secretPasskey,
      secretUserPass,
      secretToken,
      secretComment,
      secretWebSeed,
      "cdn.secret.example.com",
      "/announce",
    ] {
      #expect(!html.contains(forbidden))
      #expect(!text.contains(forbidden))
    }
    #expect(!html.contains("<script>"))
    #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; Co"))
  }

  @Test("build(url:maxDepth:) enforces bencode depth limit and rejects non-regular files")
  func buildURLRespectsMaxDepthAndRegularFile() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-ql-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let dirPreview = TorrentQuickLookPreviewBuilder.build(url: tempDir)
    #expect(dirPreview.status == .unsupported)

    let info = Self.bencodeDict([
      (
        "files",
        Self.bencodeList([
          Self.bencodeDict([
            ("length", Self.bencodeInt(128)),
            ("path", Self.bencodeList([Self.bencodeString("a"), Self.bencodeString("b.bin")])),
          ])
        ])
      ),
      ("name", Self.bencodeString("Nested")),
    ])
    let root = Self.bencodeDict([("info", info)])
    let fileURL = tempDir.appendingPathComponent("nested.torrent")
    try root.write(to: fileURL)

    let strictPreview = TorrentQuickLookPreviewBuilder.build(url: fileURL, maxDepth: 2)
    #expect(strictPreview.status == .malformed)

    let relaxedPreview = TorrentQuickLookPreviewBuilder.build(url: fileURL, maxDepth: 16)
    #expect(relaxedPreview.status == .ready)

    let symlinkURL = tempDir.appendingPathComponent("link.torrent")
    try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: fileURL)
    let symlinkPreview = TorrentQuickLookPreviewBuilder.build(url: symlinkURL)
    #expect(symlinkPreview.status == .ready)
    #expect(symlinkPreview.name == "Nested")

    let dirLinkURL = tempDir.appendingPathComponent("dir-link.torrent")
    try FileManager.default.createSymbolicLink(at: dirLinkURL, withDestinationURL: tempDir)
    let dirLinkPreview = TorrentQuickLookPreviewBuilder.build(url: dirLinkURL)
    #expect(dirLinkPreview.status == .unsupported)

    let brokenLinkURL = tempDir.appendingPathComponent("broken-link.torrent")
    let missingTarget = tempDir.appendingPathComponent("does-not-exist.torrent")
    try FileManager.default.createSymbolicLink(at: brokenLinkURL, withDestinationURL: missingTarget)
    let brokenLinkPreview = TorrentQuickLookPreviewBuilder.build(url: brokenLinkURL)
    #expect(brokenLinkPreview.status == .missing)
  }

  @Test("Multi-file entries with missing, negative, or non-integer length are unsupported")
  func multiFileInvalidLengthIsUnsupported() {
    let invalidEntries: [[(String, Data)]] = [
      [("path", Self.bencodeList([Self.bencodeString("missing.bin")]))],
      [
        ("length", Self.bencodeInt(-100)),
        ("path", Self.bencodeList([Self.bencodeString("neg.bin")])),
      ],
      [
        ("length", Self.bencodeString("100")),
        ("path", Self.bencodeList([Self.bencodeString("str.bin")])),
      ],
    ]
    for entry in invalidEntries {
      let info = Self.bencodeDict([
        ("files", Self.bencodeList([Self.bencodeDict(entry)])),
        ("name", Self.bencodeString("BadLength")),
      ])
      let root = Self.bencodeDict([("info", info)])
      let preview = TorrentQuickLookPreviewBuilder.build(data: root)
      #expect(preview.status == .unsupported)
      #expect(preview.totalSizeBytes == nil)
      #expect(preview.fileCount == nil)
    }
  }

  @Test("renderHTML breaks cleanly on byte cap without orphaning children or counting dirs")
  func renderHTMLByteCapBreaksCleanly() {
    let longDir = String(repeating: "a", count: 500) + "&<>"
    let rows = [
      TorrentQuickLookPreview.TreeRow(
        name: "ok.txt",
        depth: 0,
        isDirectory: false,
        sizeBytes: 10
      ),
      TorrentQuickLookPreview.TreeRow(
        name: longDir,
        depth: 0,
        isDirectory: true,
        sizeBytes: 20
      ),
      TorrentQuickLookPreview.TreeRow(
        name: "child-must-not-orphan.txt",
        depth: 1,
        isDirectory: false,
        sizeBytes: 20
      ),
    ]
    let preview = TorrentQuickLookPreview(
      status: .ready,
      name: "Budget",
      formatVersion: .v1,
      totalSizeBytes: 30,
      payloadSizeBytes: 30,
      fileCount: 2,
      fileTreeRows: rows
    )

    let html = TorrentQuickLookPreviewBuilder.renderHTML(for: preview, maxBytes: 2800)
    #expect(html.contains("ok.txt"))
    #expect(!html.contains("child-must-not-orphan.txt"))
    #expect(html.contains("1 additional file(s) omitted."))
  }

  @Test("Deep flat info.files path (2000 segments) completes without stack overflow")
  func deepFlatPathDoesNotStackOverflow() {
    var pathComponents: [Data] = []
    pathComponents.reserveCapacity(2000)
    for idx in 0..<2000 {
      pathComponents.append(Self.bencodeString("p\(idx)"))
    }
    let deepFile = Self.bencodeDict([
      ("length", Self.bencodeInt(42)),
      ("path", Self.bencodeList(pathComponents)),
    ])
    let info = Self.bencodeDict([
      ("files", Self.bencodeList([deepFile])),
      ("name", Self.bencodeString("UltraDeep")),
    ])
    let root = Self.bencodeDict([("info", info)])

    let preview = TorrentQuickLookPreviewBuilder.build(
      data: root,
      maxTreeDepth: 12,
      maxTreeEntries: 200
    )
    #expect(preview.status == .ready)
    #expect(preview.truncatedByDepth == true)
    #expect(preview.omittedFileCount == 1)
    #expect(preview.fileTreeRows.count == 12)
  }

  @Test("Unsupported meta version reports unknown format")
  func unsupportedMetaVersionIsUnknown() {
    let info = Self.bencodeDict([
      ("length", Self.bencodeInt(100)),
      ("meta version", Self.bencodeInt(3)),
      ("name", Self.bencodeString("FutureV3")),
    ])
    let root = Self.bencodeDict([("info", info)])
    let preview = TorrentQuickLookPreviewBuilder.build(data: root)
    #expect(preview.status == .ready)
    #expect(preview.formatVersion == .unknown)
  }

  @Test("Localization override formats preview labels deterministically")
  func localizationOverride() {
    let preview = TorrentQuickLookPreview(
      status: .ready,
      name: "Localized",
      formatVersion: .v2,
      totalSizeBytes: 256,
      payloadSizeBytes: 128,
      paddingFileCount: 1,
      fileCount: 2,
      privateFlag: true,
      fileTreeRows: [
        TorrentQuickLookPreview.TreeRow(
          name: "dir",
          depth: 0,
          isDirectory: true,
          sizeBytes: 128,
          isDepthTruncated: true
        ),
        TorrentQuickLookPreview.TreeRow(
          name: "pad.bin",
          depth: 0,
          isDirectory: false,
          sizeBytes: 128,
          isPadding: true
        ),
      ]
    )

    let enText = L10n.withLanguageMode(.english) {
      TorrentQuickLookPreviewBuilder.renderPlainText(for: preview)
    }
    let zhText = L10n.withLanguageMode(.simplifiedChinese) {
      TorrentQuickLookPreviewBuilder.renderPlainText(for: preview)
    }
    #expect(enText.contains("Status:"))
    #expect(enText.contains("[padding]"))
    #expect(enText.contains("[truncated]"))
    #expect(zhText.contains("状态:"))
    #expect(zhText.contains("[填充]"))
    #expect(zhText.contains("[已截断]"))
  }
}
