import CryptoKit
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 680 BEP 52 v2 and hybrid piece layer validation")
struct Issue680V2PieceLayerValidationTests {
  private static func bencodeInt(_ value: Int64) -> Data {
    Data("i\(value)e".utf8)
  }

  private static func bencodeBytes(_ value: Data) -> Data {
    var out = Data("\(value.count):".utf8)
    out.append(value)
    return out
  }

  private static func bencodeString(_ value: String) -> Data {
    bencodeBytes(Data(value.utf8))
  }

  private static func bencodeDict(_ entries: [(String, Data)]) -> Data {
    let sorted = entries.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
    var out = Data("d".utf8)
    for (key, value) in sorted {
      out.append(bencodeString(key))
      out.append(value)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func bencodeRawDict(_ entries: [(Data, Data)]) -> Data {
    let sorted = entries.sorted { $0.0.lexicographicallyPrecedes($1.0) }
    var out = Data("d".utf8)
    for (key, value) in sorted {
      out.append(bencodeBytes(key))
      out.append(value)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func bencodeUnsortedRawDict(_ entries: [(Data, Data)]) -> Data {
    var out = Data("d".utf8)
    for (key, value) in entries {
      out.append(bencodeBytes(key))
      out.append(value)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func makePureV2(
    name: String = "video.mkv",
    length: Int64 = 32_768,
    pieceLength: Int64 = 16_384,
    piecesRoot: Data = Data(repeating: 0x55, count: 32),
    pieceLayers: Data? = nil,
    includePieceLayers: Bool = true
  ) -> (data: Data, infoHashV2: String) {
    let leafMeta = bencodeDict([
      ("length", bencodeInt(length)),
      ("pieces root", bencodeBytes(piecesRoot)),
    ])
    let fileTree = bencodeDict([(name, bencodeDict([("", leafMeta)]))])
    let infoData = bencodeDict([
      ("file tree", fileTree),
      ("meta version", bencodeInt(2)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("private", bencodeInt(1)),
    ])
    let hash = SHA256.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    var rootEntries: [(String, Data)] = [
      ("announce", bencodeString("https://tracker.example/announce")),
      ("info", infoData),
    ]
    if includePieceLayers {
      let resolvedLayers: Data
      if let pieceLayers {
        resolvedLayers = pieceLayers
      } else if length > pieceLength {
        let count = Int(1 + (length - 1) / pieceLength)
        resolvedLayers = bencodeRawDict([
          (piecesRoot, bencodeBytes(Data(repeating: 0x77, count: count * 32)))
        ])
      } else {
        resolvedLayers = bencodeRawDict([])
      }
      rootEntries.append(("piece layers", resolvedLayers))
    }
    return (bencodeDict(rootEntries), hash)
  }

  private static func makeHybrid(
    name: String = "hybrid.mkv",
    length: Int64 = 32_768,
    pieceLength: Int64 = 16_384,
    piecesRoot: Data = Data(repeating: 0x44, count: 32),
    pieceLayers: Data? = nil,
    includePieceLayers: Bool = true,
    includeFileTree: Bool = true
  ) -> (data: Data, infoHashV1: String, infoHashV2: String) {
    let pieceCount = Int(1 + (length - 1) / pieceLength)
    var infoEntries: [(String, Data)] = [
      ("length", bencodeInt(length)),
      ("meta version", bencodeInt(2)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(Data(repeating: 0x33, count: pieceCount * 20))),
      ("private", bencodeInt(1)),
    ]
    if includeFileTree {
      let leafMeta = bencodeDict([
        ("length", bencodeInt(length)),
        ("pieces root", bencodeBytes(piecesRoot)),
      ])
      let fileTree = bencodeDict([(name, bencodeDict([("", leafMeta)]))])
      infoEntries.append(("file tree", fileTree))
    }
    let infoData = bencodeDict(infoEntries)
    let v1 = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let v2 = SHA256.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    var rootEntries: [(String, Data)] = [
      ("announce", bencodeString("https://tracker.example/announce")),
      ("info", infoData),
    ]
    if includePieceLayers {
      let resolvedLayers: Data
      if let pieceLayers {
        resolvedLayers = pieceLayers
      } else if length > pieceLength {
        resolvedLayers = bencodeRawDict([
          (piecesRoot, bencodeBytes(Data(repeating: 0x66, count: pieceCount * 32)))
        ])
      } else {
        resolvedLayers = bencodeRawDict([])
      }
      rootEntries.append(("piece layers", resolvedLayers))
    }
    return (bencodeDict(rootEntries), v1, v2)
  }

  private static func makeTamperedPayload(
    taskID: String,
    infoHashV1: String?,
    infoHashV2: String?,
    rawData: Data,
    filename: String
  ) -> TaskArchivePayload {
    let sha = TaskMetadataValidator.sha256Hex(rawData)
    let stubTorrent = Torrent(
      id: TorrentID(taskID),
      transmissionID: nil,
      name: filename,
      status: .seed,
      percentDone: 1.0,
      totalSize: 32_768,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 32_768,
      downloadedEver: 32_768,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [],
      labels: [],
      category: nil,
      autoManaged: nil,
      hashString: taskID,
      isPrivate: true,
      isPrivateUnknown: false
    )
    let record = TaskMetadataRecord(
      taskID: taskID,
      infoHashV1: infoHashV1,
      infoHashV2: infoHashV2,
      wireID: nil,
      name: filename,
      downloadDir: "/downloads",
      fileNames: [filename],
      daemonTorrentFilePath: nil,
      totalSize: 32_768,
      labels: [],
      category: nil,
      autoManaged: nil,
      limits: TaskArchiveLimits(torrent: stubTorrent),
      isPrivate: true,
      sanitizedTrackerHosts: ["tracker.example"],
      provenance: .authorizedTaskArchive,
      status: .validatedOriginal,
      confirmation: .structurallyValid,
      embeddedOriginalSHA256: sha,
      statusNote: nil
    )
    let original = EmbeddedOriginalTorrent(
      taskID: taskID,
      sha256Hex: sha,
      infoHashV1: infoHashV1,
      infoHashV2: infoHashV2,
      suggestedFilename: filename,
      rawData: rawData
    )
    let resolution = TaskOriginalResolutionResult(
      taskID: taskID,
      status: .validated,
      confirmation: .structurallyValid,
      provenance: .authorizedTaskArchive,
      reason: "Test fixture.",
      nextAction: "Validate.",
      infoHashV1: infoHashV1,
      infoHashV2: infoHashV2,
      sanitizedTrackerHosts: ["tracker.example"],
      originalSHA256: sha
    )
    return TaskArchivePayload(
      schemaVersion: TaskArchivePayload.currentSchemaVersion,
      sourceEngine: EngineKind.qbittorrent.rawValue,
      sourceVersion: "5.0.0",
      capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
      scope: .server,
      includedOriginals: true,
      isComplete: true,
      incompleteReasons: [],
      counts: TaskArchiveCounts(
        selectedCount: 1,
        validatedOriginalsCount: 1,
        inventoryOnlyCount: 0,
        conflictCount: 0,
        skippedCount: 0
      ),
      tasks: [record],
      originals: [original],
      resolutions: [resolution]
    )
  }

  @Test("Valid multi-piece pure v2 original validates, seals, reopens, and recovers")
  func validMultiPiecePureV2RoundTrip() throws {
    let valid = Self.makePureV2()
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: valid.data,
      suggestedFilename: "valid-v2.torrent",
      provenance: .approvedMetadataFolder
    )
    #expect(candidate.infoHashV2 == valid.infoHashV2)

    let payload = Self.makeTamperedPayload(
      taskID: valid.infoHashV2,
      infoHashV1: nil,
      infoHashV2: valid.infoHashV2,
      rawData: valid.data,
      filename: "valid-v2.torrent"
    )
    let sealed = try TaskMetadataArchiveService.seal(
      payload: payload,
      password: "correct horse battery staple",
      iterations: 10_000
    )
    let reopened = try TaskMetadataArchiveService.openAndValidateOffline(
      data: sealed,
      password: "correct horse battery staple"
    )
    #expect(reopened.payload.originals.count == 1)

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue680-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let recovered = try TaskMetadataArchiveService.recoverValidatedOriginals(
      from: reopened,
      taskIDs: [valid.infoHashV2],
      destinationDirectory: tempDir,
      acknowledgePlaintextCredentials: true
    )
    #expect(recovered.recoveredFiles.count == 1)
  }

  @Test("Rejects pure v2 multi-piece original with missing piece layers everywhere")
  func rejectsMissingPieceLayersPureV2() throws {
    let missing = Self.makePureV2(includePieceLayers: false)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: missing.data,
        suggestedFilename: "missing-layers.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let payload = Self.makeTamperedPayload(
      taskID: missing.infoHashV2,
      infoHashV1: nil,
      infoHashV2: missing.infoHashV2,
      rawData: missing.data,
      filename: "missing-layers.torrent"
    )
    #expect(throws: TaskArchiveError.self) {
      try TaskMetadataArchiveService.validatePayload(payload)
    }
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.seal(
        payload: payload,
        password: "correct horse battery staple",
        iterations: 10_000
      )
    }
  }

  @Test("Rejects pure v2 multi-piece original with wrong root, short, long, or extra layers")
  func rejectsMismatchedPieceLayersPureV2() {
    let root = Data(repeating: 0x55, count: 32)
    let wrongRoot = Data(repeating: 0x99, count: 32)
    let validLayer = Data(repeating: 0x77, count: 64)

    let wrongRootLayers = Self.bencodeRawDict([(wrongRoot, Self.bencodeBytes(validLayer))])
    let wrongRootTorrent = Self.makePureV2(piecesRoot: root, pieceLayers: wrongRootLayers)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: wrongRootTorrent.data,
        suggestedFilename: "wrong-root.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let shortLayers = Self.bencodeRawDict([
      (root, Self.bencodeBytes(Data(repeating: 0x77, count: 32)))
    ])
    let shortTorrent = Self.makePureV2(piecesRoot: root, pieceLayers: shortLayers)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: shortTorrent.data,
        suggestedFilename: "short-layer.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let longLayers = Self.bencodeRawDict([
      (root, Self.bencodeBytes(Data(repeating: 0x77, count: 96)))
    ])
    let longTorrent = Self.makePureV2(piecesRoot: root, pieceLayers: longLayers)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: longTorrent.data,
        suggestedFilename: "long-layer.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let extraLayers = Self.bencodeRawDict([
      (root, Self.bencodeBytes(validLayer)),
      (wrongRoot, Self.bencodeBytes(validLayer)),
    ])
    let extraTorrent = Self.makePureV2(piecesRoot: root, pieceLayers: extraLayers)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: extraTorrent.data,
        suggestedFilename: "extra-layer.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let duplicateLayers = Self.bencodeUnsortedRawDict([
      (root, Self.bencodeBytes(validLayer)),
      (root, Self.bencodeBytes(validLayer)),
    ])
    let dupTorrent = Self.makePureV2(piecesRoot: root, pieceLayers: duplicateLayers)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: dupTorrent.data,
        suggestedFilename: "dup-layer.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }

  @Test("Validates hybrid multi-piece layouts and rejects incomplete or wrong-root layers")
  func hybridPieceLayerValidation() throws {
    let validHybrid = Self.makeHybrid()
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: validHybrid.data,
      suggestedFilename: "valid-hybrid.torrent",
      provenance: .approvedMetadataFolder
    )
    #expect(candidate.infoHashV1 == validHybrid.infoHashV1)
    #expect(candidate.infoHashV2 == validHybrid.infoHashV2)

    let missing = Self.makeHybrid(includePieceLayers: false)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: missing.data,
        suggestedFilename: "missing-hybrid.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let wrongRoot = Self.bencodeRawDict([
      (Data(repeating: 0xAA, count: 32), Self.bencodeBytes(Data(repeating: 0x66, count: 64)))
    ])
    let wrongHybrid = Self.makeHybrid(pieceLayers: wrongRoot)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: wrongHybrid.data,
        suggestedFilename: "wrong-hybrid.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let shortLayer = Self.bencodeRawDict([
      (Data(repeating: 0x44, count: 32), Self.bencodeBytes(Data(repeating: 0x66, count: 32)))
    ])
    let shortHybrid = Self.makeHybrid(pieceLayers: shortLayer)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: shortHybrid.data,
        suggestedFilename: "short-hybrid.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    let missingTree = Self.makeHybrid(includeFileTree: false)
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: missingTree.data,
        suggestedFilename: "no-tree-hybrid.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }

  @Test("Allows omitted or empty piece layers for single-piece v2 and rejects stray entries")
  func singlePieceV2LayerRules() throws {
    let omitted = Self.makePureV2(length: 16_384, includePieceLayers: false)
    _ = try TaskMetadataValidator.validateCandidate(
      data: omitted.data,
      suggestedFilename: "single-omitted.torrent",
      provenance: .approvedMetadataFolder
    )

    let empty = Self.makePureV2(
      length: 16_384,
      pieceLayers: Self.bencodeRawDict([])
    )
    _ = try TaskMetadataValidator.validateCandidate(
      data: empty.data,
      suggestedFilename: "single-empty.torrent",
      provenance: .approvedMetadataFolder
    )

    let root = Data(repeating: 0x55, count: 32)
    let unexpected = Self.makePureV2(
      length: 16_384,
      piecesRoot: root,
      pieceLayers: Self.bencodeRawDict([
        (root, Self.bencodeBytes(Data(repeating: 0x88, count: 32)))
      ])
    )
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: unexpected.data,
        suggestedFilename: "single-unexpected.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }

  @Test("Handles duplicate multi-piece roots consistently and rejects conflicting lengths")
  func duplicateRootsInFileTree() throws {
    let sharedRoot = Data(repeating: 0xAB, count: 32)
    func buildTwoFileV2(secondLength: Int64) -> Data {
      let leafA = Self.bencodeDict([
        ("length", Self.bencodeInt(32_768)),
        ("pieces root", Self.bencodeBytes(sharedRoot)),
      ])
      let leafB = Self.bencodeDict([
        ("length", Self.bencodeInt(secondLength)),
        ("pieces root", Self.bencodeBytes(sharedRoot)),
      ])
      let fileTree = Self.bencodeDict([
        ("a.bin", Self.bencodeDict([("", leafA)])),
        ("b.bin", Self.bencodeDict([("", leafB)])),
      ])
      let info = Self.bencodeDict([
        ("file tree", fileTree),
        ("meta version", Self.bencodeInt(2)),
        ("name", Self.bencodeString("bundle")),
        ("piece length", Self.bencodeInt(16_384)),
        ("private", Self.bencodeInt(1)),
      ])
      let layers = Self.bencodeRawDict([
        (sharedRoot, Self.bencodeBytes(Data(repeating: 0xCD, count: 64)))
      ])
      return Self.bencodeDict([
        ("announce", Self.bencodeString("https://tracker.example/announce")),
        ("info", info),
        ("piece layers", layers),
      ])
    }

    _ = try TaskMetadataValidator.validateCandidate(
      data: buildTwoFileV2(secondLength: 32_768),
      suggestedFilename: "shared-ok.torrent",
      provenance: .approvedMetadataFolder
    )
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: buildTwoFileV2(secondLength: 49_152),
        suggestedFilename: "shared-conflict.torrent",
        provenance: .approvedMetadataFolder
      )
    }
    // Single-piece vs multi-piece sharing the same root must be rejected.
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: buildTwoFileV2(secondLength: 16_384),
        suggestedFilename: "shared-single-multi.torrent",
        provenance: .approvedMetadataFolder
      )
    }
    // Same piece-count bucket (2 pieces at 16,384) with differing exact lengths must be rejected.
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: buildTwoFileV2(secondLength: 20_000),
        suggestedFilename: "shared-same-bucket.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }

  @Test("Rejects duplicate keys in info, file tree, and leaf dictionaries")
  func rejectsDuplicateV2Keys() {
    let root = Data(repeating: 0x55, count: 32)
    func bencodeUnsortedDict(_ entries: [(String, Data)]) -> Data {
      var out = Data("d".utf8)
      for (key, value) in entries {
        out.append(Self.bencodeString(key))
        out.append(value)
      }
      out.append(UInt8(ascii: "e"))
      return out
    }
    func wrapRoot(info: Data, layers: Data? = nil) -> Data {
      var entries: [(String, Data)] = [
        ("announce", Self.bencodeString("https://tracker.example/announce")),
        ("info", info),
      ]
      if let layers {
        entries.append(("piece layers", layers))
      }
      return Self.bencodeDict(entries)
    }
    let multiLeaf = Self.bencodeDict([
      ("length", Self.bencodeInt(32_768)),
      ("pieces root", Self.bencodeBytes(root)),
    ])
    let singleLeaf = Self.bencodeDict([
      ("length", Self.bencodeInt(16_384)),
      ("pieces root", Self.bencodeBytes(root)),
    ])
    let multiTree = Self.bencodeDict([("a.bin", Self.bencodeDict([("", multiLeaf)]))])
    let singleTree = Self.bencodeDict([("a.bin", Self.bencodeDict([("", singleLeaf)]))])

    let dupMetaInfo = bencodeUnsortedDict([
      ("file tree", multiTree),
      ("meta version", Self.bencodeInt(2)),
      ("meta version", Self.bencodeInt(1)),
      ("name", Self.bencodeString("a.bin")),
      ("piece length", Self.bencodeInt(16_384)),
    ])
    let dupPieceLenInfo = bencodeUnsortedDict([
      ("file tree", multiTree),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("a.bin")),
      ("piece length", Self.bencodeInt(16_384)),
      ("piece length", Self.bencodeInt(32_768)),
    ])
    let dupFileTreeInfo = bencodeUnsortedDict([
      ("file tree", multiTree),
      ("file tree", singleTree),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("a.bin")),
      ("piece length", Self.bencodeInt(16_384)),
    ])
    let dupLengthLeaf = bencodeUnsortedDict([
      ("length", Self.bencodeInt(32_768)),
      ("length", Self.bencodeInt(16_384)),
      ("pieces root", Self.bencodeBytes(root)),
    ])
    let dupLengthInfo = Self.bencodeDict([
      ("file tree", Self.bencodeDict([("a.bin", Self.bencodeDict([("", dupLengthLeaf)]))])),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("a.bin")),
      ("piece length", Self.bencodeInt(16_384)),
    ])
    let dupAttrLeaf = bencodeUnsortedDict([
      ("attr", Self.bencodeString("")),
      ("attr", Self.bencodeString("p")),
      ("length", Self.bencodeInt(32_768)),
      ("pieces root", Self.bencodeBytes(root)),
    ])
    let dupAttrInfo = Self.bencodeDict([
      ("file tree", Self.bencodeDict([("a.bin", Self.bencodeDict([("", dupAttrLeaf)]))])),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("a.bin")),
      ("piece length", Self.bencodeInt(16_384)),
    ])

    for (name, info) in [
      ("dup-meta.torrent", dupMetaInfo),
      ("dup-piece-len.torrent", dupPieceLenInfo),
      ("dup-file-tree.torrent", dupFileTreeInfo),
      ("dup-length.torrent", dupLengthInfo),
      ("dup-attr.torrent", dupAttrInfo),
    ] {
      #expect(throws: TaskArchiveError.self) {
        _ = try TaskMetadataValidator.validateCandidate(
          data: wrapRoot(info: info),
          suggestedFilename: name,
          provenance: .approvedMetadataFolder
        )
      }
    }
  }

  @Test("Cross-checks hybrid single-file and multi-file v1 layout against file tree")
  func hybridCrossChecksV1AndV2Layouts() throws {
    let rootA = Data(repeating: 0x41, count: 32)
    let rootB = Data(repeating: 0x42, count: 32)

    // Single-file hybrid mismatch: v1 length=32768, file tree length=16384, no piece layers.
    let singleLeafShort = Self.bencodeDict([
      ("length", Self.bencodeInt(16_384)),
      ("pieces root", Self.bencodeBytes(rootA)),
    ])
    let singleMismatchInfo = Self.bencodeDict([
      ("file tree", Self.bencodeDict([("movie.mkv", Self.bencodeDict([("", singleLeafShort)]))])),
      ("length", Self.bencodeInt(32_768)),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("movie.mkv")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x11, count: 40))),
      ("private", Self.bencodeInt(1)),
    ])
    let singleMismatch = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.example/announce")),
      ("info", singleMismatchInfo),
    ])
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: singleMismatch,
        suggestedFilename: "hybrid-single-mismatch.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    // Valid multi-file hybrid with leading torrent name prefix in file tree.
    let v1Files =
      Data("l".utf8)
      + Self.bencodeDict([
        ("length", Self.bencodeInt(32_768)),
        ("path", Data("l".utf8) + Self.bencodeString("a.bin") + Data("e".utf8)),
      ])
      + Self.bencodeDict([
        ("length", Self.bencodeInt(16_384)),
        ("path", Data("l".utf8) + Self.bencodeString("b.bin") + Data("e".utf8)),
      ])
      + Data("e".utf8)
    let validTree = Self.bencodeDict([
      (
        "Bundle",
        Self.bencodeDict([
          (
            "a.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(32_768)),
                  ("pieces root", Self.bencodeBytes(rootA)),
                ])
              )
            ])
          ),
          (
            "b.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(16_384)),
                  ("pieces root", Self.bencodeBytes(rootB)),
                ])
              )
            ])
          ),
        ])
      )
    ])
    let validMultiInfo = Self.bencodeDict([
      ("file tree", validTree),
      ("files", v1Files),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("Bundle")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x22, count: 60))),
      ("private", Self.bencodeInt(1)),
    ])
    let validMultiLayers = Self.bencodeRawDict([
      (rootA, Self.bencodeBytes(Data(repeating: 0x33, count: 64)))
    ])
    let validMultiHybrid = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.example/announce")),
      ("info", validMultiInfo),
      ("piece layers", validMultiLayers),
    ])
    _ = try TaskMetadataValidator.validateCandidate(
      data: validMultiHybrid,
      suggestedFilename: "hybrid-multi-valid.torrent",
      provenance: .approvedMetadataFolder
    )

    // Multi-file hybrid mismatch: file tree omits the multi-piece file a.bin.
    let omittedTree = Self.bencodeDict([
      (
        "Bundle",
        Self.bencodeDict([
          (
            "b.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(16_384)),
                  ("pieces root", Self.bencodeBytes(rootB)),
                ])
              )
            ])
          )
        ])
      )
    ])
    let omittedInfo = Self.bencodeDict([
      ("file tree", omittedTree),
      ("files", v1Files),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("Bundle")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x22, count: 60))),
      ("private", Self.bencodeInt(1)),
    ])
    let omittedHybrid = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.example/announce")),
      ("info", omittedInfo),
    ])
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: omittedHybrid,
        suggestedFilename: "hybrid-multi-omitted.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    // Multi-file hybrid mismatch: file tree marks multi-piece file as padding.
    let paddedTree = Self.bencodeDict([
      (
        "Bundle",
        Self.bencodeDict([
          (
            "a.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("attr", Self.bencodeString("p")),
                  ("length", Self.bencodeInt(32_768)),
                ])
              )
            ])
          ),
          (
            "b.bin",
            Self.bencodeDict([
              (
                "",
                Self.bencodeDict([
                  ("length", Self.bencodeInt(16_384)),
                  ("pieces root", Self.bencodeBytes(rootB)),
                ])
              )
            ])
          ),
        ])
      )
    ])
    let paddedInfo = Self.bencodeDict([
      ("file tree", paddedTree),
      ("files", v1Files),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("Bundle")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x22, count: 60))),
      ("private", Self.bencodeInt(1)),
    ])
    let paddedHybrid = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.example/announce")),
      ("info", paddedInfo),
    ])
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: paddedHybrid,
        suggestedFilename: "hybrid-multi-padded.torrent",
        provenance: .approvedMetadataFolder
      )
    }
  }
}
