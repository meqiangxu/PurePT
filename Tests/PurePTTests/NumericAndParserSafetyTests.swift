import AppKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class SafetyDiscoveredURLsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var batches: [[URL]] = []

  func append(_ urls: [URL]) {
    lock.withLock {
      batches.append(urls)
    }
  }

  var flattened: [URL] {
    lock.withLock {
      batches.flatMap { $0 }
    }
  }
}

private func bencodeString(_ text: String) -> String {
  let bytes = Data(text.utf8)
  return "\(bytes.count):\(text)"
}

@Suite("Numeric, Parser, and Formatter Safety")
struct NumericAndParserSafetyTests {

  private static func makeUserDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "NumericAndParserSafety")
  }

  private static func makeValidSingleFileTorrentData(
    name: String = "Ubuntu.24.04.iso",
    length: Int64 = 4_096,
    announce: String? = "https://tracker.example.com/announce?passkey=secret"
  ) -> Data {
    var root = "d"
    if let announce {
      root += bencodeString("announce") + bencodeString(announce)
    }
    root += bencodeString("info")
    root += "d"
    root += bencodeString("length") + "i\(length)e"
    root += bencodeString("name") + bencodeString(name)
    root += bencodeString("piece length") + "i262144e"
    root += bencodeString("pieces") + "20:01234567890123456789"
    root += "e"
    root += "e"
    return Data(root.utf8)
  }

  // MARK: - 1. Bencode Overflow & Malformed Length Fuzzing

  @Test("BencodeDecoder rejects overflowing and malformed byte lengths without trapping")
  func testBencodeOverflowAndMalformedLengths() throws {
    let malformedPayloads = [
      "d9223372036854775800:a",
      "d9223372036854775807:a",
      "9223372036854775807:a",
      "d+1:ai1ee",
      "d-1:ai1ee",
      "d:ai1ee",
      "d4:infod4:name3:abce9223372036854775800:ze",
      "i99999999999999999999999e",
      "ie",
      "",
    ]

    for payload in malformedPayloads {
      #expect(throws: TorrentFileParser.ParseError.invalidBencode) {
        try TorrentFileParser.parse(data: Data(payload.utf8))
      }
    }
  }

  @Test("Zero-copy Data slices with non-zero startIndex parse accurately")
  func testZeroCopyDataSliceParsing() throws {
    let prefix = Data("JUNK_PREFIX_BYTES".utf8)
    let torrent = Self.makeValidSingleFileTorrentData(name: "Slice.mkv", length: 8_192)
    var combined = Data()
    combined.append(prefix)
    combined.append(torrent)
    let slice = combined[prefix.count..<combined.count]
    #expect(slice.startIndex > 0)

    let metadata = try TorrentFileParser.parse(data: slice)
    #expect(metadata.name == "Slice.mkv")
    #expect(metadata.totalSize == 8_192)
    #expect(metadata.torrentFileBytes == Int64(torrent.count))
  }

  // MARK: - 2. Bencode Nesting Depth Limit

  @Test("BencodeDecoder enforces max nesting depth on main and 512KB utility queues")
  func testBencodeNestingDepthLimitAndUtilityQueueSafety() async throws {
    let deepLists = Data(
      (String(repeating: "l", count: 10_000) + String(repeating: "e", count: 10_000)).utf8)
    let deepDicts = Data(
      (String(repeating: "d1:a", count: 1_000) + "i1e" + String(repeating: "e", count: 1_000)).utf8)

    #expect(throws: TorrentFileParser.ParseError.invalidBencode) {
      try TorrentFileParser.parse(data: deepLists)
    }
    #expect(throws: TorrentFileParser.ParseError.invalidBencode) {
      try TorrentFileParser.parse(data: deepDicts)
    }

    // Verify exact maxDepth boundary: depth 4 passes with maxDepth=5, fails with maxDepth=4.
    // Root dict (0) -> info dict (1) -> files list (2) -> file dict (3) -> path list (4)
    let fileDict =
      "d"
      + bencodeString("length") + "i100e"
      + bencodeString("path") + "l" + bencodeString("file") + "e"
      + "e"
    let infoDict =
      "d"
      + bencodeString("files") + "l" + fileDict + "e"
      + bencodeString("name") + bencodeString("abc")
      + "e"
    let nestedTorrent = Data(("d" + bencodeString("info") + infoDict + "e").utf8)
    let parsedAtBoundary = try TorrentFileParser.parse(data: nestedTorrent, maxDepth: 5)
    #expect(parsedAtBoundary.totalSize == 100)
    #expect(throws: TorrentFileParser.ParseError.invalidBencode) {
      try TorrentFileParser.parse(data: nestedTorrent, maxDepth: 4)
    }

    // Exercise on a background DispatchQueue with constrained utility stack.
    let queueError: Error? = await withCheckedContinuation { continuation in
      let queue = DispatchQueue(label: "com.purept.tests.bencode-depth", qos: .utility)
      queue.async {
        do {
          _ = try TorrentFileParser.parse(data: deepLists)
          continuation.resume(returning: nil)
        } catch {
          continuation.resume(returning: error)
        }
      }
    }
    #expect(queueError as? TorrentFileParser.ParseError == .invalidBencode)
  }

  // MARK: - 3. File Size Cap & WatchFolderMonitor Resilience

  @Test("TorrentFileParser rejects oversized files and Data payloads cleanly")
  func testTorrentFileParserSizeCap() throws {
    let validData = Self.makeValidSingleFileTorrentData(name: "Sized.iso", length: 1_024)
    let exactCap = try TorrentFileParser.parse(data: validData, maxBytes: validData.count)
    #expect(exactCap.name == "Sized.iso")

    let smallCap = validData.count - 1
    do {
      _ = try TorrentFileParser.parse(data: validData, maxBytes: smallCap)
      Issue.record("Expected fileTooLarge when Data exceeds maxBytes")
    } catch let error as TorrentFileParser.ParseError {
      #expect(error == .fileTooLarge(maxBytes: smallCap))
      #expect(error.errorDescription?.isEmpty == false)
    }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-SizeCap-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("capped.torrent")
    try validData.write(to: fileURL)

    let exactURL = try TorrentFileParser.parse(url: fileURL, maxBytes: validData.count)
    #expect(exactURL.name == "Sized.iso")

    #expect(throws: TorrentFileParser.ParseError.fileTooLarge(maxBytes: smallCap)) {
      try TorrentFileParser.parse(url: fileURL, maxBytes: smallCap)
    }
  }

  @Test("WatchFolderMonitor skips malformed, deeply nested, and overflowing .torrent files")
  func testWatchFolderMonitorResilienceAgainstHostileTorrents() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-WatchHostile-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let monitor = WatchFolderMonitor(debounceDelay: 0.02, retryDelay: 0.02, maxParseRetries: 1)
    defer { monitor.stop() }

    let discovered = SafetyDiscoveredURLsBox()
    _ = monitor.start(
      directoryURL: tempDir,
      onDiscovered: { urls in discovered.append(urls) },
      onStatusChange: { _ in }
    )

    let deepLists = Data(
      (String(repeating: "l", count: 8_000) + String(repeating: "e", count: 8_000)).utf8
    )
    let overflowFile = tempDir.appendingPathComponent("overflow.torrent")
    let deepFile = tempDir.appendingPathComponent("deep.torrent")
    let validFile = tempDir.appendingPathComponent("valid.torrent")

    try Data("d9223372036854775800:a".utf8).write(to: overflowFile)
    try deepLists.write(to: deepFile)
    try Self.makeValidSingleFileTorrentData(name: "Healthy.mkv").write(to: validFile)

    try await TestAsyncWait.waitUntil(description: "valid.torrent discovery") {
      discovered.flattened.contains { $0.lastPathComponent == "valid.torrent" }
    }

    let foundNames = discovered.flattened.map(\.lastPathComponent)
    #expect(foundNames == ["valid.torrent"])
  }

  // MARK: - 4. Saturating 64-Bit Byte Totals

  @Test("TorrentFileParser and TorrentFileTree saturate overflowing Int64 file totals")
  func testSaturatingByteTotalsInParserAndTrees() throws {
    let maxMinusTen = Int64.max - 10
    let file0 =
      "d" + bencodeString("length") + "i\(maxMinusTen)e"
      + bencodeString("path") + "l" + bencodeString("a.bin") + "ee"
    let file1 =
      "d" + bencodeString("length") + "i1000e"
      + bencodeString("path") + "l" + bencodeString("b.bin") + "ee"
    let file2 =
      "d" + bencodeString("length") + "i\(Int64.max)e"
      + bencodeString("path") + "l" + bencodeString("sub") + bencodeString("c.bin") + "ee"
    let info =
      "d"
      + bencodeString("files") + "l" + file0 + file1 + file2 + "e"
      + bencodeString("name") + bencodeString("Mega.Pack")
      + "e"
    let multiBencode = Data(("d" + bencodeString("info") + info + "e").utf8)

    let metadata = try TorrentFileParser.parse(data: multiBencode)
    #expect(metadata.totalSize == Int64.max)
    #expect(metadata.fileCount == 3)

    let tree = TorrentFileTreeBuilder.buildTree(from: metadata.files)
    let allSelected = Set(metadata.files.map(\.index))
    #expect(
      TorrentFileTreeBuilder.selectedSizeBytes(for: metadata.files, selectedIndices: allSelected)
        == Int64.max
    )
    let rootSizes = Dictionary(
      uniqueKeysWithValues: metadata.files.map { ($0.index, $0.length) }
    )
    for node in tree {
      #expect(node.selectedSizeBytes(in: allSelected, fileSizesByIndex: rootSizes) > 0)
    }

    let filtered = TorrentFileTreeBuilder.filterTree(tree, query: "bin")
    let filteredTotal = filtered.reduce(Int64(0)) { $0.saturatingAdding($1.sizeBytes) }
    #expect(filteredTotal == Int64.max)

    let entries = [
      TorrentFileEntry(
        id: 0,
        name: "Dir/Part1.bin",
        length: maxMinusTen,
        bytesCompleted: maxMinusTen,
        wanted: true,
        priority: 0
      ),
      TorrentFileEntry(
        id: 1,
        name: "Dir/Part2.bin",
        length: 5_000,
        bytesCompleted: 5_000,
        wanted: true,
        priority: 0
      ),
    ]
    let inspectorTree = InspectorFileTreeBuilder.buildTree(from: entries)
    let dirNode = try #require(inspectorTree.first)
    #expect(dirNode.totalBytes == Int64.max)
    #expect(dirNode.completedBytes == Int64.max)

    let filteredInspector = InspectorFileTreeBuilder.filterTree(inspectorTree, query: "Part")
    #expect(filteredInspector.first?.totalBytes == Int64.max)
    #expect(filteredInspector.first?.completedBytes == Int64.max)
  }

  @Test(
    "TorrentFileTreeBuilder.selectionSummary, MoveDataPolicy, and AppState speeds saturate Int64")
  @MainActor
  func testSaturatingSelectionSummaryMoveDataAndAppStateSpeeds() async throws {
    let maxMinusTen = Int64.max - 10
    let parsedFiles = [
      TorrentParsedFile(index: 0, pathComponents: ["FolderA", "part1.bin"], length: maxMinusTen),
      TorrentParsedFile(index: 1, pathComponents: ["FolderA", "part2.bin"], length: 5_000),
      TorrentParsedFile(index: 2, pathComponents: ["FolderB", "part3.bin"], length: Int64.max),
    ]
    let selectionTree = TorrentFileTreeBuilder.buildTree(from: parsedFiles)
    let sizeByIndex = Dictionary(uniqueKeysWithValues: parsedFiles.map { ($0.index, $0.length) })
    let summary = TorrentFileTreeBuilder.selectionSummary(
      for: selectionTree,
      selectedIndices: Set([0, 1, 2]),
      fileSizesByIndex: sizeByIndex
    )
    let folderA = try #require(selectionTree.first(where: { $0.name == "FolderA" }))
    #expect(summary.metricsByNodeID[folderA.id]?.selectedBytes == Int64.max)
    #expect(summary.totalSelectedBytes == Int64.max)

    let overflowTorrents = [
      Torrent(
        id: TorrentID("t1"),
        transmissionID: 1,
        name: "OverflowA",
        status: .seed,
        percentDone: 1.0,
        totalSize: maxMinusTen,
        leftUntilDone: 0,
        rateDownload: maxMinusTen,
        rateUpload: maxMinusTen,
        uploadRatio: 1.0,
        uploadedEver: 0,
        downloadedEver: 0,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 0,
        sizeWhenDone: maxMinusTen
      ),
      Torrent(
        id: TorrentID("t2"),
        transmissionID: 2,
        name: "OverflowB",
        status: .seed,
        percentDone: 1.0,
        totalSize: 5_000,
        leftUntilDone: 0,
        rateDownload: 1_000,
        rateUpload: 2_000,
        uploadRatio: 1.0,
        uploadedEver: 0,
        downloadedEver: 0,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 0,
        sizeWhenDone: 5_000
      ),
      Torrent(
        id: TorrentID("t3"),
        transmissionID: 3,
        name: "NegativeIgnored",
        status: .seed,
        percentDone: 1.0,
        totalSize: -100,
        leftUntilDone: 0,
        rateDownload: -500,
        rateUpload: -500,
        uploadRatio: 1.0,
        uploadedEver: 0,
        downloadedEver: 0,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 0,
        sizeWhenDone: -100
      ),
    ]
    #expect(MoveDataPolicy.totalDataBytes(for: overflowTorrents) == Int64.max)

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "saturatingSpeeds")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(userDefaults: defaults, autoStartPolling: false)
    appState.connectionState = .connected
    appState.sessionStats = nil
    appState.torrents = overflowTorrents
    #expect(appState.totalDownloadSpeed == Int64.max)
    #expect(appState.totalUploadSpeed == Int64.max)
  }

  // MARK: - 5. Empty UTF-8 Fallbacks & BEP 0012 announce-list

  @Test("TorrentFileParser falls back from empty utf-8 fields and extracts announce-list")
  func testEmptyUTF8FallbacksAndAnnounceList() throws {
    let url = URL(fileURLWithPath: "/tmp/FallbackRelease.torrent")
    let file0 =
      "d" + bencodeString("length") + "i512e"
      + bencodeString("path") + "l" + bencodeString("Season") + bencodeString("Ep.mkv") + "e"
      + bencodeString("path.utf-8") + "le"
      + "e"
    let file1 =
      "d" + bencodeString("length") + "i256e"
      + bencodeString("path") + "l" + bencodeString("") + "e"
      + bencodeString("path.utf-8") + "l" + bencodeString("  ") + "e"
      + "e"
    let file2 =
      "d" + bencodeString("length") + "i128e"
      + bencodeString("path") + "l" + bencodeString("a.txt") + "e"
      + "e"
    let announceList =
      "l"
      + "l" + bencodeString("") + "e"
      + "l" + bencodeString("https://tracker.pt.example/announce?passkey=k1") + "e"
      + "l" + bencodeString("https://backup.pt.example/announce?passkey=k2") + "e"
      + "e"
    let info =
      "d"
      + bencodeString("files") + "l" + file0 + file1 + file2 + "e"
      + bencodeString("name") + bencodeString("Valid.Name.1")
      + bencodeString("name.utf-8") + bencodeString("")
      + "e"
    let bencode = Data(
      ("d"
        + bencodeString("announce-list") + announceList
        + bencodeString("info") + info
        + "e").utf8
    )

    let metadata = try TorrentFileParser.parse(data: bencode, sourceURL: url)
    #expect(metadata.name == "Valid.Name.1")
    #expect(metadata.files[0].pathComponents == ["Season", "Ep.mkv"])
    #expect(metadata.files[1].pathComponents == ["File 2"])
    #expect(metadata.files[2].pathComponents == ["a.txt"])
    #expect(metadata.announceURL == "https://tracker.pt.example/announce?passkey=k1")
    #expect(metadata.trackerHost == "tracker.pt.example")
    #expect(metadata.trackerHost?.contains("k1") == false)

    // Both name.utf-8 and name empty -> falls back to sourceURL filename, then Untitled Torrent.
    let emptyNames = Data("d4:infod6:lengthi64e4:name0:10:name.utf-82:  ee".utf8)
    let fromURL = try TorrentFileParser.parse(data: emptyNames, sourceURL: url)
    #expect(fromURL.name == "FallbackRelease")
    let noURL = try TorrentFileParser.parse(data: emptyNames, sourceURL: nil)
    #expect(noURL.name == "Untitled Torrent")
  }

  // MARK: - 6. AppState.pollingInterval & PollingBackoffPolicy Safety

  @Test(
    "AppState.pollingInterval sanitizes NaN, Infinity, and out-of-range values without recursion")
  @MainActor
  func testAppStatePollingIntervalAndBackoffSafety() throws {
    let (defaults, suite) = try Self.makeUserDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer()
    )

    for badValue in [Double.nan, Double.signalingNaN, Double.infinity, -Double.infinity] {
      appState.pollingInterval = badValue
      #expect(appState.pollingInterval == AppState.defaultPollingInterval)
      #expect(defaults.double(forKey: "PurePT.pollingInterval") == AppState.defaultPollingInterval)
    }

    appState.pollingInterval = -10.0
    #expect(appState.pollingInterval == 0.5)
    appState.pollingInterval = 0.0
    #expect(appState.pollingInterval == 0.5)
    appState.pollingInterval = 0.2
    #expect(appState.pollingInterval == 0.5)
    appState.pollingInterval = 100.0
    #expect(appState.pollingInterval == 30.0)
    appState.pollingInterval = 1e308
    #expect(appState.pollingInterval == 30.0)

    // Corrupted UserDefaults values must be sanitized in AppState.init.
    let corruptedCases: [(Double, Double)] = [
      (.nan, 1.5),
      (.infinity, 1.5),
      (-.infinity, 1.5),
      (-5.0, 0.5),
      (0.0, 0.5),
      (1e20, 30.0),
    ]
    for (stored, expected) in corruptedCases {
      defaults.set(stored, forKey: "PurePT.pollingInterval")
      let reloaded = AppState(
        userDefaults: defaults,
        autoStartPolling: false,
        notificationDeliverer: NoopNotificationDeliverer()
      )
      #expect(reloaded.pollingInterval == expected)
    }

    // Sleep nanoseconds and PollingBackoffPolicy remain finite and bounded.
    #expect(AppState.pollingSleepNanoseconds(for: .nan) == 1_500_000_000)
    #expect(AppState.pollingSleepNanoseconds(for: .infinity) == 1_500_000_000)
    #expect(AppState.pollingSleepNanoseconds(for: -.infinity) == 1_500_000_000)
    #expect(AppState.pollingSleepNanoseconds(for: -5.0) == 500_000_000)
    #expect(AppState.pollingSleepNanoseconds(for: 1e20) == 30_000_000_000)

    let backoff = PollingBackoffPolicy()
    #expect(backoff.nextDelay(baseInterval: .nan) == 1.5)
    #expect(backoff.nextDelay(baseInterval: .infinity) == 1.5)
    #expect(backoff.nextDelay(baseInterval: -10.0) == 0.5)
    #expect(backoff.nextDelay(baseInterval: 1e100) == 30.0)
  }

  // MARK: - 7. TorrentPieceMap Overflow, Truncation & Downsampling

  @Test(
    "TorrentPieceMap rejects overflow pieceCounts, truncated buffers, and matches exact buckets")
  func testTorrentPieceMapOverflowAndDownsampling() throws {
    let invalidCounts = [
      Int.max,
      Int.max - 7,
      Int.max - 1,
      Int.min,
      -1,
      0,
      TorrentPieceMap.maxPieceCount + 1,
    ]
    for count in invalidCounts {
      #expect(
        TorrentPieceMap(torrentID: TorrentID("t1"), piecesBase64: "AA==", pieceCount: count) == nil
      )
    }

    #expect(
      TorrentPieceMap(torrentID: TorrentID("t1"), piecesBase64: "AA==", pieceCount: 16) == nil
    )
    #expect(
      TorrentPieceMap(torrentID: TorrentID("t1"), piecesBase64: "AA==", pieceCount: 1_000_000)
        == nil
    )

    let hugeBase64 = String(repeating: "A", count: TorrentPieceMap.maxEncodedBase64Bytes + 4)
    #expect(
      TorrentPieceMap(torrentID: TorrentID("t1"), piecesBase64: hugeBase64, pieceCount: 8) == nil
    )

    // Extreme bucketCount must not overflow bucket boundary arithmetic.
    let smallMap = try #require(
      TorrentPieceMap(
        torrentID: TorrentID("t2"),
        piecesBase64: Data([0xA5]).base64EncodedString(),
        pieceCount: 8
      )
    )
    #expect(smallMap.completionBuckets(bucketCount: Int.max).count == 8)
    #expect(smallMap.completionBuckets(bucketCount: 0).isEmpty)
    #expect(smallMap.completionBuckets(bucketCount: -5).isEmpty)

    // Verify fast byte-level bucket downsampling matches naive bit-by-bit reference.
    let pieceCount = 1_003
    let byteCount = (pieceCount - 1) / 8 + 1
    let patternBytes = (0..<byteCount).map { UInt8(($0 * 73 + 19) & 0xFF) }
    let mixedMap = try #require(
      TorrentPieceMap(
        torrentID: TorrentID("t3"),
        piecesBase64: Data(patternBytes).base64EncodedString(),
        pieceCount: pieceCount
      )
    )
    let bucketCount = 37
    let fastBuckets = mixedMap.completionBuckets(bucketCount: bucketCount)
    #expect(fastBuckets.count == bucketCount)
    for bucketIndex in 0..<bucketCount {
      let start = (bucketIndex * pieceCount) / bucketCount
      let rawEnd = ((bucketIndex + 1) * pieceCount) / bucketCount
      let end = min(pieceCount, max(start + 1, rawEnd))
      var expectedPresent = 0
      for pieceIndex in start..<end where mixedMap.hasPiece(at: pieceIndex) {
        expectedPresent += 1
      }
      let expected = Double(expectedPresent) / Double(max(1, end - start))
      #expect(abs(fastBuckets[bucketIndex] - expected) < 1e-12)
    }
  }

  // MARK: - 8. Formatters & DockTile Float-to-Int Safety

  @Test("Formatters and DockTile rendering handle NaN, Infinity, and extreme finite values safely")
  @MainActor
  func testFormattersAndDockTileSafety() {
    let extremeTimestamps: [TimeInterval] = [
      .nan,
      .infinity,
      -.infinity,
      -100,
      0,
      1e30,
      Double.greatestFiniteMagnitude,
      Double(Int64.max),
      Double(Int64.max) * 2,
    ]
    let extremeNows: [Date] = [
      Date(timeIntervalSince1970: 1_700_000_000),
      Date(timeIntervalSince1970: 1e30),
      Date.distantFuture,
      Date.distantPast,
    ]

    for timestamp in extremeTimestamps {
      _ = Formatters.absoluteDate(timestamp)
      for now in extremeNows {
        _ = Formatters.compactRelativeDate(timestamp, now: now)
        _ = Formatters.relativeDate(timestamp, now: now)
      }
    }

    #expect(Formatters.compactRelativeDate(.nan) == "—")
    #expect(Formatters.compactRelativeDate(.infinity) == "—")
    #expect(Formatters.compactRelativeDate(-.infinity) == "—")
    #expect(Formatters.compactRelativeDate(1e30) == L10n.string("Just now"))
    #expect(Formatters.percent(.nan) == "0.0%")
    #expect(Formatters.percent(.infinity) == "100%")
    #expect(Formatters.percent(-.infinity) == "0.0%")

    // DockTilePresentation.build with NaN / Infinity percentDone and totalSize == 0.
    let nanTorrent = Torrent(
      id: TorrentID("t77"),
      transmissionID: 77,
      name: "NaN.iso",
      status: .download,
      percentDone: .nan,
      totalSize: 0,
      leftUntilDone: 0,
      rateDownload: 1_024,
      rateUpload: 0,
      uploadRatio: 0,
      uploadedEver: 0,
      downloadedEver: 0,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/tmp",
      addedDate: 1_700_000_000,
      trackerStats: [],
      files: [],
      fileStats: [],
      labels: []
    )
    let presentation = DockTilePresentation.build(
      mode: .speedAndProgress,
      isConnected: true,
      torrents: [nanTorrent],
      totalDownloadSpeed: 1_024
    )
    #expect(presentation.quantizedProgressPercent == 0)
    #expect(presentation.progress == 0)

    // DockTileBadgeView.renderPreviewBitmap with non-finite, negative, zero, and huge sizes/scales.
    let invalidSizes = [
      NSSize(width: CGFloat.nan, height: 128),
      NSSize(width: 128, height: CGFloat.infinity),
      NSSize(width: 0, height: 128),
      NSSize(width: -10, height: 128),
      NSSize(width: 1e20, height: 1e20),
    ]
    let invalidScales: [CGFloat] = [.nan, .infinity, -.infinity, 0, -2, 1e20]
    for size in invalidSizes {
      for scale in invalidScales {
        let image = DockTileBadgeView.renderPreviewBitmap(
          presentation: presentation,
          baseIcon: nil,
          size: size,
          scale: scale
        )
        #expect(image.size.width <= DockTileBadgeView.maxPreviewDimensionPoints)
        #expect(image.size.height <= DockTileBadgeView.maxPreviewDimensionPoints)
      }
    }
  }
}
