import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor AsyncInspectorGate {
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
  private(set) var arrivedCount: Int = 0

  func waitForArrival(targetCount: Int) async {
    if arrivedCount >= targetCount { return }
    await withCheckedContinuation { continuation in
      arrivalWaiters.append(continuation)
    }
  }

  func pauseRequest() async {
    arrivedCount += 1
    let pending = arrivalWaiters
    arrivalWaiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func releaseAll() {
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }
}

private final class InspectorMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let method: String
    let fields: [String]
    let ids: [Int]
    let filesWanted: [Int]?
    let filesUnwanted: [Int]?
    let priorityHigh: [Int]?
    let priorityNormal: [Int]?
    let priorityLow: [Int]?
  }

  private let lock = NSLock()
  private var recorded: [RecordedCall] = []
  private var torrentsListJSON: String
  private var pieceTorrentsJSONByID: [Int: String]
  private var gateForPiecesID: Int?
  private let gate: AsyncInspectorGate?

  init(
    torrentsListJSON: String = "[]",
    pieceTorrentsJSONByID: [Int: String] = [:],
    gateForPiecesID: Int? = nil,
    gate: AsyncInspectorGate? = nil
  ) {
    self.torrentsListJSON = torrentsListJSON
    self.pieceTorrentsJSONByID = pieceTorrentsJSONByID
    self.gateForPiecesID = gateForPiecesID
    self.gate = gate
  }

  var calls: [RecordedCall] {
    lock.withLock { recorded }
  }

  func setTorrentsListJSON(_ json: String) {
    lock.withLock { torrentsListJSON = json }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let args = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let call = RecordedCall(
      method: method,
      fields: args["fields"] as? [String] ?? [],
      ids: args["ids"] as? [Int] ?? [],
      filesWanted: args["files-wanted"] as? [Int],
      filesUnwanted: args["files-unwanted"] as? [Int],
      priorityHigh: args["priority-high"] as? [Int],
      priorityNormal: args["priority-normal"] as? [Int],
      priorityLow: args["priority-low"] as? [Int]
    )

    let (listJSON, pieceByID, gatedID) = lock.withLock {
      recorded.append(call)
      return (torrentsListJSON, pieceTorrentsJSONByID, gateForPiecesID)
    }

    if method == "torrent-get",
      call.fields.contains("pieces"),
      let gatedID,
      call.ids.contains(gatedID),
      let gate
    {
      await gate.pauseRequest()
    }

    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )

    switch method {
    case "torrent-get":
      if call.ids.count == 1, let singleID = call.ids.first, let customJSON = pieceByID[singleID] {
        let payload = Data(#"{"result":"success","arguments":{"torrents":[\#(customJSON)]}}"#.utf8)
        return (payload, response)
      }
      let payload = Data(#"{"result":"success","arguments":{"torrents":\#(listJSON)}}"#.utf8)
      return (payload, response)

    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/tmp/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "peer-port": 51413
          }
        }
        """.utf8
      )
      return (json, response)

    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": 0,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 10
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 10
            }
          }
        }
        """.utf8
      )
      return (json, response)

    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("Inspector Tree, Piece Map & Tracker Monogram Tests")
struct InspectorTreePieceMapAndTrackerTests {
  // MARK: - Inspector File Tree Tests

  @Test("Nested Bluray and multi-season hierarchy sorts naturally with dirs before files")
  func testInspectorFileTreeHierarchyAndSorting() {
    let entries: [TorrentFileEntry] = [
      TorrentFileEntry(
        id: 0, name: "Show.S01-S10/readme.nfo", length: 500, bytesCompleted: 500,
        wanted: true, priority: 0
      ),
      TorrentFileEntry(
        id: 1, name: "Show.S01-S10/Season 10/ep01.mkv", length: 2_000, bytesCompleted: 1_000,
        wanted: true, priority: 1
      ),
      TorrentFileEntry(
        id: 2, name: "Show.S01-S10/Season 2/ep01.mkv", length: 1_000, bytesCompleted: 1_000,
        wanted: false, priority: -1
      ),
      TorrentFileEntry(
        id: 3, name: "Show.S01-S10/BDMV/STREAM/00001.m2ts", length: 4_000, bytesCompleted: 2_000,
        wanted: true, priority: 0
      ),
    ]

    let roots = InspectorFileTreeBuilder.buildTree(from: entries)
    #expect(roots.count == 1)
    let topDir = roots[0]
    #expect(topDir.isDirectory)
    #expect(topDir.name == "Show.S01-S10")
    #expect(topDir.id == "dir:Show.S01-S10")
    #expect(topDir.totalBytes == 7_500)
    #expect(topDir.completedBytes == 4_500)
    #expect(topDir.wantedFileCount == 3)
    #expect(topDir.totalFileCount == 4)
    #expect(topDir.wantedState == .some)
    #expect(topDir.priorityState == .mixed)

    // Directories before files; natural sort: BDMV < Season 2 < Season 10 < readme.nfo
    #expect(topDir.children.map(\.name) == ["BDMV", "Season 2", "Season 10", "readme.nfo"])
    #expect(topDir.children[0].isDirectory)
    #expect(topDir.children[1].isDirectory)
    #expect(topDir.children[2].isDirectory)
    #expect(!topDir.children[3].isDirectory)

    let bdmvStream = topDir.children[0].children[0]
    #expect(bdmvStream.name == "STREAM")
    #expect(bdmvStream.children[0].fileCategory == .video)
    #expect(bdmvStream.children[0].optionalChildren == nil)
    #expect(topDir.optionalChildren != nil)
  }

  @Test("Single-file root, path normalization, zero-byte files, and collision IDs")
  func testInspectorFileTreeEdgeCases() {
    let single = InspectorFileTreeBuilder.buildTree(from: [
      TorrentFileEntry(
        id: 0, name: "Ubuntu.iso", length: 1_000, bytesCompleted: 500, wanted: true, priority: 0
      )
    ])
    #expect(single.count == 1)
    #expect(!single[0].isDirectory)
    #expect(single[0].name == "Ubuntu.iso")
    #expect(single[0].fileCategory == .video)
    #expect(single[0].optionalChildren == nil)

    let weirdPaths: [TorrentFileEntry] = [
      TorrentFileEntry(
        id: 0, name: "//./Folder///file.srt", length: 0, bytesCompleted: 0,
        wanted: true, priority: 1
      ),
      TorrentFileEntry(
        id: 1, name: "Folder", length: 100, bytesCompleted: 50,
        wanted: true, priority: 1
      ),
      TorrentFileEntry(
        id: 2, name: "///", length: 200, bytesCompleted: 100,
        wanted: false, priority: -1
      ),
    ]
    let nodes = InspectorFileTreeBuilder.buildTree(from: weirdPaths)
    #expect(nodes.count == 3)
    #expect(nodes[0].id == "dir:Folder")
    #expect(nodes[0].isDirectory)
    #expect(nodes[0].priorityState == .uniform(.high))
    #expect(nodes[0].children[0].progress == 1.0)
    #expect(!nodes[0].children[0].progress.isNaN)
    #expect(nodes[0].children[0].fileCategory == .subtitle)

    #expect(nodes[1].id == "file:2")
    #expect(!nodes[1].isDirectory)
    #expect(nodes[1].name == "File 3")

    #expect(nodes[2].id == "file:1")
    #expect(!nodes[2].isDirectory)
    #expect(nodes[2].name == "Folder")
  }

  @Test("Tri-state wanted aggregation, toggle targets, and priority aggregation")
  func testInspectorFileTreeWantedAndPriorityAggregation() {
    let allWantedHigh: [TorrentFileEntry] = [
      TorrentFileEntry(
        id: 0, name: "Album/01.flac", length: 100, bytesCompleted: 100, wanted: true, priority: 5
      ),
      TorrentFileEntry(
        id: 1, name: "Album/02.flac", length: 100, bytesCompleted: 50, wanted: true, priority: 1
      ),
    ]
    let highTree = InspectorFileTreeBuilder.buildTree(from: allWantedHigh)
    #expect(highTree[0].wantedState == .all)
    #expect(highTree[0].priorityState == .uniform(.high))
    #expect(InspectorFileTreeBuilder.targetWantedValue(forToggling: highTree[0]) == false)

    let noneWantedLow: [TorrentFileEntry] = [
      TorrentFileEntry(
        id: 0, name: "Album/01.flac", length: 100, bytesCompleted: 0, wanted: false, priority: -5
      ),
      TorrentFileEntry(
        id: 1, name: "Album/02.flac", length: 100, bytesCompleted: 0, wanted: false, priority: -1
      ),
    ]
    let lowTree = InspectorFileTreeBuilder.buildTree(from: noneWantedLow)
    #expect(lowTree[0].wantedState == .none)
    #expect(lowTree[0].priorityState == .uniform(.low))
    #expect(InspectorFileTreeBuilder.targetWantedValue(forToggling: lowTree[0]) == true)

    let partialMixed: [TorrentFileEntry] = [
      TorrentFileEntry(
        id: 0, name: "Album/01.flac", length: 100, bytesCompleted: 100, wanted: true, priority: 0
      ),
      TorrentFileEntry(
        id: 1, name: "Album/02.flac", length: 100, bytesCompleted: 0, wanted: false, priority: 1
      ),
    ]
    let mixedTree = InspectorFileTreeBuilder.buildTree(from: partialMixed)
    #expect(mixedTree[0].wantedState == .some)
    #expect(mixedTree[0].priorityState == .mixed)
    #expect(mixedTree[0].priorityState.label == "Mixed")
    #expect(InspectorFileTreeBuilder.targetWantedValue(forToggling: mixedTree[0]) == true)
  }

  @Test("File category detection maps media, archive, NFO, image, and unknown extensions")
  func testFileCategoryDetection() {
    #expect(TorrentFileCategory.detect(forFileName: "Movie.MKV") == .video)
    #expect(TorrentFileCategory.detect(forFileName: "00001.m2ts") == .video)
    #expect(TorrentFileCategory.detect(forFileName: "Track01.FLAC") == .audio)
    #expect(TorrentFileCategory.detect(forFileName: "SACD.dsf") == .audio)
    #expect(TorrentFileCategory.detect(forFileName: "English.ASS") == .subtitle)
    #expect(TorrentFileCategory.detect(forFileName: "Subs.sup") == .subtitle)
    #expect(TorrentFileCategory.detect(forFileName: "release.rar") == .archive)
    #expect(TorrentFileCategory.detect(forFileName: "release.r00") == .archive)
    #expect(TorrentFileCategory.detect(forFileName: "release.001") == .archive)
    #expect(TorrentFileCategory.detect(forFileName: "release.nfo") == .textNFO)
    #expect(TorrentFileCategory.detect(forFileName: "checksum.sfv") == .textNFO)
    #expect(TorrentFileCategory.detect(forFileName: "cover.JPG") == .image)
    #expect(TorrentFileCategory.detect(forFileName: "README") == .other)
    #expect(TorrentFileCategory.detect(forFileName: ".DS_Store") == .other)
    #expect(TorrentFileCategory.detect(forFileName: "data.bin") == .other)
  }

  // MARK: - Piece Map Tests

  @Test("MSB-first bitfield decoding and trailing padding bit masking")
  func testPieceMapMSBDecodingAndTrailingMasking() throws {
    // Byte 0: 0x80 (1000_0000) -> piece 0 only
    // Byte 1: 0x01 (0000_0001) -> piece 15 only
    let bytes16 = Data([0x80, 0x01]).base64EncodedString()
    let map16 = try #require(
      TorrentPieceMap(
        torrentID: TorrentID("t1"),
        piecesBase64: bytes16,
        pieceCount: 16,
        pieceSize: 1_048_576
      )
    )
    #expect(map16.hasPiece(at: 0))
    #expect(!map16.hasPiece(at: 1))
    #expect(!map16.hasPiece(at: 7))
    #expect(!map16.hasPiece(at: 8))
    #expect(map16.hasPiece(at: 15))
    #expect(!map16.hasPiece(at: -1))
    #expect(!map16.hasPiece(at: 16))
    #expect(map16.completedCount == 2)
    #expect(!map16.isComplete)

    // 0xA0 (1010_0000) -> pieces 0 and 2
    let bytes8 = Data([0xA0]).base64EncodedString()
    let map8 = try #require(
      TorrentPieceMap(
        torrentID: TorrentID("t2"),
        piecesBase64: bytes8,
        pieceCount: 8,
        pieceSize: 262_144
      )
    )
    #expect(map8.hasPiece(at: 0))
    #expect(!map8.hasPiece(at: 1))
    #expect(map8.hasPiece(at: 2))
    #expect(map8.completedCount == 2)

    // Non-multiple-of-8: pieceCount == 10 with [0xFF, 0xFF] must mask trailing 6 bits
    let allOnesTwoBytes = Data([0xFF, 0xFF]).base64EncodedString()
    let map10 = try #require(
      TorrentPieceMap(torrentID: TorrentID("t3"), piecesBase64: allOnesTwoBytes, pieceCount: 10)
    )
    #expect(map10.completedCount == 10)
    #expect(map10.isComplete)
    #expect(map10.completionFraction == 1.0)
  }

  @Test("Piece map handles invalid base64, zero pieceCount, and truncated buffers safely")
  func testPieceMapInvalidAndTruncatedInputs() throws {
    let tid1 = TorrentID("t1")
    #expect(TorrentPieceMap(torrentID: tid1, piecesBase64: "AQ==", pieceCount: 0) == nil)
    #expect(TorrentPieceMap(torrentID: tid1, piecesBase64: "", pieceCount: 8) == nil)
    #expect(
      TorrentPieceMap(torrentID: tid1, piecesBase64: "not-valid-base64!", pieceCount: 8) == nil)

    // Truncated: 16 pieces expected (2 bytes) but only 1 byte delivered -> rejected
    let truncated = TorrentPieceMap(
      torrentID: tid1,
      piecesBase64: Data([0x80]).base64EncodedString(),
      pieceCount: 16
    )
    #expect(truncated == nil)
  }

  @Test("Piece map completionBuckets supports exact 1:1 and large downsampling")
  func testPieceMapCompletionBuckets() throws {
    let smallData = Data([0xA0]).base64EncodedString()
    let smallMap = try #require(
      TorrentPieceMap(torrentID: TorrentID("t1"), piecesBase64: smallData, pieceCount: 4)
    )
    #expect(smallMap.completionBuckets(bucketCount: 64) == [1.0, 0.0, 1.0, 0.0])
    #expect(smallMap.completionBuckets(bucketCount: 0).isEmpty)

    // 10,000 pieces: first 5,000 complete (0xFF), next 5,000 missing (0x00)
    var largeBytes = [UInt8](repeating: 0xFF, count: 625)
    largeBytes.append(contentsOf: [UInt8](repeating: 0x00, count: 625))
    let largeMap = try #require(
      TorrentPieceMap(
        torrentID: TorrentID("t9"),
        piecesBase64: Data(largeBytes).base64EncodedString(),
        pieceCount: 10_000
      )
    )
    #expect(largeMap.completedCount == 5_000)
    let buckets = largeMap.completionBuckets(bucketCount: 250)
    #expect(buckets.count == 250)
    #expect(buckets.prefix(125).allSatisfy { $0 == 1.0 })
    #expect(buckets.suffix(125).allSatisfy { $0 == 0.0 })
  }

  // MARK: - Tracker Monogram & WCAG Palette Tests

  @Test("Root domain, monogram, passkey safety, and deterministic palette index")
  func testTrackerMonogramAndPasskeySafety() {
    let url1 = "https://tracker.m-team.cc/announce.php?passkey=supersecret999"
    let url2 = "https://kp.m-team.cc:443/announce?passkey=anothersecret"
    let id1 = TrackerMonogramUtility.identity(for: url1)
    let id2 = TrackerMonogramUtility.identity(for: url2)

    #expect(id1.displayHost == "tracker.m-team.cc")
    #expect(id1.rootDomain == "m-team.cc")
    #expect(id1.monogram == "MT")
    #expect(!id1.displayHost.contains("supersecret999"))
    #expect(id2.rootDomain == "m-team.cc")
    #expect(id2.monogram == "MT")
    #expect(id1.paletteIndex == id2.paletteIndex)

    let coUK = TrackerMonogramUtility.identity(for: "announce.site.co.uk:8443")
    #expect(coUK.rootDomain == "site.co.uk")
    #expect(coUK.monogram == "SI")

    let singleWord = TrackerMonogramUtility.identity(for: "tracker.redacted.sh")
    #expect(singleWord.rootDomain == "redacted.sh")
    #expect(singleWord.monogram == "RE")

    let singleChar = TrackerMonogramUtility.identity(for: "x.io")
    #expect(singleChar.monogram == "X")

    let ipv4 = TrackerMonogramUtility.identity(for: "http://127.0.0.1:9091/announce")
    #expect(ipv4.rootDomain == "127.0.0.1")
    #expect(ipv4.monogram == "IP")

    let ipv6 = TrackerMonogramUtility.identity(for: "https://[2001:db8::1]:8443/announce")
    #expect(ipv6.rootDomain == "2001:db8::1")
    #expect(ipv6.monogram == "IP")
  }

  @Test("All 12 palette entries satisfy WCAG AA >= 4.5:1 contrast in Light and Dark modes")
  func testTrackerPaletteWCAGContrast() {
    #expect(TrackerMonogramUtility.palette.count == 12)
    let lightWindowSurface = TrackerRGB(red: 1.0, green: 1.0, blue: 1.0)
    let darkWindowSurface = TrackerRGB(red: 0.12, green: 0.12, blue: 0.13)

    for entry in TrackerMonogramUtility.palette {
      let lightBadgeRatio = entry.lightForeground.contrastRatio(with: entry.lightBadgeFill)
      let lightSurfaceRatio = entry.lightForeground.contrastRatio(with: lightWindowSurface)
      let darkBadgeRatio = entry.darkForeground.contrastRatio(with: entry.darkBadgeFill)
      let darkSurfaceRatio = entry.darkForeground.contrastRatio(with: darkWindowSurface)

      #expect(lightBadgeRatio >= 4.5, "Light badge contrast failed for \(entry.name)")
      #expect(lightSurfaceRatio >= 4.5, "Light surface contrast failed for \(entry.name)")
      #expect(darkBadgeRatio >= 4.5, "Dark badge contrast failed for \(entry.name)")
      #expect(darkSurfaceRatio >= 4.5, "Dark surface contrast failed for \(entry.name)")
    }
  }

  // MARK: - RPC & AppState Integration Tests

  @Test("RPC client omits pieces in bulk poll and validates file indices for wanted/priority")
  func testRPCClientPiecesAndFileOperations() async throws {
    let pieceB64 = Data([0xFF, 0x80]).base64EncodedString()
    let singleTorrentJSON = """
      {
        "id": 1,
        "name": "Sample.Release",
        "status": 4,
        "percentDone": 0.5625,
        "totalSize": 16000000,
        "leftUntilDone": 7000000,
        "rateDownload": 1000,
        "rateUpload": 0,
        "uploadRatio": 0.0,
        "uploadedEver": 0,
        "downloadedEver": 9000000,
        "eta": 10,
        "error": 0,
        "errorString": "",
        "downloadDir": "/tmp",
        "addedDate": 1733300000,
        "pieces": "\(pieceB64)",
        "pieceCount": 16,
        "pieceSize": 1048576,
        "peers": []
      }
      """

    let transport = InspectorMockTransport(
      torrentsListJSON: "[\(singleTorrentJSON)]",
      pieceTorrentsJSONByID: [1: singleTorrentJSON]
    )
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    _ = try await client.getTorrents()
    let bulkCall = try #require(transport.calls.last)
    #expect(!bulkCall.fields.contains("files"))
    #expect(!bulkCall.fields.contains("fileStats"))
    #expect(!bulkCall.fields.contains("pieces"))
    #expect(!bulkCall.fields.contains("pieceCount"))
    #expect(!bulkCall.fields.contains("pieceSize"))

    let id1 = TorrentID.fallback(transmissionID: 1)
    let detailed = try await client.getTorrents(
      ids: [id1], includeFiles: true, includePeers: true, includePieces: true)
    let pieceCall = try #require(transport.calls.last)
    #expect(pieceCall.fields.contains("files"))
    #expect(pieceCall.fields.contains("fileStats"))
    #expect(pieceCall.fields.contains("peers"))
    #expect(pieceCall.fields.contains("pieces"))
    #expect(pieceCall.fields.contains("pieceCount"))
    #expect(pieceCall.fields.contains("pieceSize"))
    let decodedPieceMap = try #require(detailed.first?.pieceMap)
    #expect(decodedPieceMap.completedCount == 9)
    #expect(decodedPieceMap.pieceSize == 1_048_576)

    // Priority mutations send exact JSON keys and deduplicated sorted indices
    try await client.setFilesPriority(torrentID: id1, fileIndices: [3, 1, 3], priority: .high)
    let highCall = try #require(transport.calls.last)
    #expect(highCall.priorityHigh == [1, 3])
    #expect(highCall.priorityNormal == nil)
    #expect(highCall.priorityLow == nil)

    try await client.setFilesPriority(torrentID: id1, fileIndices: [2], priority: .normal)
    let normalCall = try #require(transport.calls.last)
    #expect(normalCall.priorityNormal == [2])

    try await client.setFilesPriority(torrentID: id1, fileIndices: [0, 4], priority: .low)
    let lowCall = try #require(transport.calls.last)
    #expect(lowCall.priorityLow == [0, 4])

    // Multi-index folder wanted update
    try await client.setFilesWanted(torrentID: id1, fileIndices: [5, 2, 5], wanted: false)
    let wantedCall = try #require(transport.calls.last)
    #expect(wantedCall.filesUnwanted == [2, 5])
    #expect(wantedCall.filesWanted == nil)

    // Reject empty or negative indices
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setFilesWanted(torrentID: id1, fileIndices: [], wanted: true)
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setFilesWanted(torrentID: id1, fileIndices: [-1], wanted: true)
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setFilesPriority(torrentID: id1, fileIndices: [], priority: .high)
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await client.setFilesPriority(torrentID: id1, fileIndices: [-2], priority: .low)
    }
  }

  @Test(
    "AppState loads piece map on demand, skips redundant completed fetch, and guards stale replies")
  @MainActor
  func testAppStateOnDemandPieceMapAndFileActions() async throws {
    let completedB64 = Data([0xFF]).base64EncodedString()
    let partialB64 = Data([0xF0]).base64EncodedString()

    let torrent1Summary = """
      {
        "id": 1,
        "name": "Completed.Torrent",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 8000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 100,
        "uploadRatio": 1.2,
        "uploadedEver": 9600,
        "downloadedEver": 8000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/tmp",
        "addedDate": 1733300000,
        "doneDate": 1733300100,
        "files": [{"name": "Folder/a.mkv", "length": 8000, "bytesCompleted": 8000}],
        "fileStats": [{"bytesCompleted": 8000, "wanted": true, "priority": 0}]
      }
      """
    let torrent2Summary = """
      {
        "id": 2,
        "name": "Downloading.Torrent",
        "status": 4,
        "percentDone": 0.5,
        "totalSize": 8000,
        "leftUntilDone": 4000,
        "rateDownload": 500,
        "rateUpload": 0,
        "uploadRatio": 0.0,
        "uploadedEver": 0,
        "downloadedEver": 4000,
        "eta": 8,
        "error": 0,
        "errorString": "",
        "downloadDir": "/tmp",
        "addedDate": 1733300010,
        "files": [{"name": "b.mkv", "length": 8000, "bytesCompleted": 4000}],
        "fileStats": [{"bytesCompleted": 4000, "wanted": true, "priority": 0}]
      }
      """
    let torrent1Detailed = """
      {
        "id": 1,
        "name": "Completed.Torrent",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 8000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 100,
        "uploadRatio": 1.2,
        "uploadedEver": 9600,
        "downloadedEver": 8000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/tmp",
        "addedDate": 1733300000,
        "doneDate": 1733300100,
        "pieces": "\(completedB64)",
        "pieceCount": 8,
        "pieceSize": 1000,
        "peers": []
      }
      """
    let torrent2Detailed = """
      {
        "id": 2,
        "name": "Downloading.Torrent",
        "status": 4,
        "percentDone": 0.5,
        "totalSize": 8000,
        "leftUntilDone": 4000,
        "rateDownload": 500,
        "rateUpload": 0,
        "uploadRatio": 0.0,
        "uploadedEver": 0,
        "downloadedEver": 4000,
        "eta": 8,
        "error": 0,
        "errorString": "",
        "downloadDir": "/tmp",
        "addedDate": 1733300010,
        "pieces": "\(partialB64)",
        "pieceCount": 8,
        "pieceSize": 1000,
        "peers": []
      }
      """

    let gate = AsyncInspectorGate()
    let transport = InspectorMockTransport(
      torrentsListJSON: "[\(torrent1Summary), \(torrent2Summary)]",
      pieceTorrentsJSONByID: [1: torrent1Detailed, 2: torrent2Detailed],
      gateForPiecesID: 2,
      gate: gate
    )

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "inspector")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let secondProfile = ServerProfile(name: "Secondary", host: "127.0.0.1", port: 9092)
    let state = AppState(
      profiles: [.defaultLocal, secondProfile],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.count == 2)
    #expect(state.selectedTorrentPieceMap == nil)

    // Select torrent 1 and refresh inspector details
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    state.selectedTorrentID = id1
    await state.refreshSelectedTorrentInspectorDetails()
    #expect(state.selectedTorrentPieceMap?.torrentID == id1)
    #expect(state.selectedTorrentPieceMap?.isComplete == true)
    #expect(state.isLoadingSelectedTorrentPieceMap == false)

    // Second tick for completed torrent 1 skips redundant pieces field
    await state.refreshSelectedTorrentInspectorDetails()
    let torrent1DetailCalls = transport.calls.filter {
      $0.method == "torrent-get" && $0.ids == [1]
    }
    #expect(torrent1DetailCalls.count == 2)
    #expect(torrent1DetailCalls[0].fields.contains("pieces"))
    #expect(!torrent1DetailCalls[1].fields.contains("pieces"))

    // Test stale response guard: start gated fetch for torrent 2, then switch back to 1 mid-flight
    state.selectedTorrentID = id2
    #expect(state.selectedTorrentPieceMap == nil)
    let staleTask = Task {
      await state.refreshSelectedTorrentInspectorDetails()
    }
    await gate.waitForArrival(targetCount: 1)
    state.selectedTorrentID = id1
    await gate.releaseAll()
    await staleTask.value
    #expect(state.selectedTorrentPieceMap == nil)

    // Profile switch clears selectedTorrentPieceMap
    await state.refreshSelectedTorrentInspectorDetails()
    #expect(state.selectedTorrentPieceMap?.torrentID == id1)
    state.selectProfile(secondProfile.id)
    #expect(state.selectedTorrentPieceMap == nil)
    #expect(state.isLoadingSelectedTorrentPieceMap == false)

    // AppState file wanted & priority actions (and empty short-circuit)
    let callCountBeforeEmpty = transport.calls.count
    await state.setFilesWanted(torrentID: id1, fileIndices: [], wanted: true)
    await state.setFilesPriority(torrentID: id1, fileIndices: [-1], priority: .high)
    #expect(transport.calls.count == callCountBeforeEmpty)

    await state.setFilesWanted(torrentID: id1, fileIndices: [0], wanted: false)
    let wantedMutation = transport.calls.first(where: {
      $0.method == "torrent-set" && $0.filesUnwanted == [0]
    })
    #expect(wantedMutation != nil)

    await state.setFilesPriority(torrentID: id1, fileIndices: [0], priority: .high)
    let priorityMutation = transport.calls.first(where: {
      $0.method == "torrent-set" && $0.priorityHigh == [0]
    })
    #expect(priorityMutation != nil)
  }
}
