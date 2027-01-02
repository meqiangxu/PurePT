import CryptoKit
import Darwin
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 383 Task Metadata Archive & Offline Recovery")
struct Issue383TaskMetadataArchiveTests {
  private static let testIterations = 10_000
  private static let testPassword = "synthetic-task-archive-passphrase"

  // MARK: - Synthetic Bencode Fixture Builders

  private static func bencodeString(_ value: String) -> Data {
    let bytes = Data(value.utf8)
    var out = Data("\(bytes.count):".utf8)
    out.append(bytes)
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
    let sorted = entries.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
    var out = Data("d".utf8)
    for (key, value) in sorted {
      out.append(bencodeString(key))
      out.append(value)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func bencodeList(_ items: [Data]) -> Data {
    var out = Data("l".utf8)
    for item in items {
      out.append(item)
    }
    out.append(UInt8(ascii: "e"))
    return out
  }

  private static func makeV1Torrent(
    name: String,
    announce: String = "https://tracker.example/announce?passkey=SECRETKEY123",
    announceList: [[String]]? = nil,
    isPrivate: Bool = true,
    length: Int64 = 1024,
    pieceLength: Int64 = 16_384,
    pieceSeed: UInt8 = 0xAA
  ) -> (data: Data, infoHashV1: String) {
    let pieceCount = max(1, Int(1 + (length - 1) / pieceLength))
    let pieces = Data(repeating: pieceSeed, count: pieceCount * 20)
    let infoEntries: [(String, Data)] = [
      ("length", bencodeInt(length)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(pieces)),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ]
    let infoData = bencodeDict(infoEntries)
    let hash = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()

    var rootEntries: [(String, Data)] = [
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ]
    if let announceList {
      let encodedTiers = announceList.map { tier in
        bencodeList(tier.map(bencodeString))
      }
      rootEntries.append(("announce-list", bencodeList(encodedTiers)))
    }
    return (bencodeDict(rootEntries), hash)
  }

  private static func makePureV2Torrent(
    name: String,
    announce: String = "https://tracker.example/announce?passkey=V2SECRET",
    isPrivate: Bool = true,
    length: Int64 = 32_768,
    pieceLength: Int64 = 16_384,
    rootSeed: UInt8 = 0x55
  ) -> (data: Data, infoHashV2: String) {
    let piecesRoot = Data(repeating: rootSeed, count: 32)
    let leafMeta = bencodeDict([
      ("length", bencodeInt(length)),
      ("pieces root", bencodeBytes(piecesRoot)),
    ])
    let fileEntry = bencodeDict([("", leafMeta)])
    let fileTree = bencodeDict([(name, fileEntry)])
    let infoData = bencodeDict([
      ("file tree", fileTree),
      ("meta version", bencodeInt(2)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ])
    let hash = SHA256.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    var rootEntries: [(String, Data)] = [
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ]
    if length > pieceLength {
      let pieceCount = Int(1 + (length - 1) / pieceLength)
      let layer = Data(repeating: rootSeed &+ 1, count: pieceCount * 32)
      var pieceLayers = Data("d".utf8)
      pieceLayers.append(bencodeBytes(piecesRoot))
      pieceLayers.append(bencodeBytes(layer))
      pieceLayers.append(UInt8(ascii: "e"))
      rootEntries.append(("piece layers", pieceLayers))
    }
    let rootData = bencodeDict(rootEntries)
    return (rootData, hash)
  }

  private static func makeHybridTorrent(
    name: String,
    announce: String = "https://tracker.example/announce?passkey=HYBRIDSECRET",
    isPrivate: Bool = true,
    length: Int64 = 16_384,
    pieceLength: Int64 = 16_384
  ) -> (data: Data, infoHashV1: String, infoHashV2: String) {
    let pieces = Data(repeating: 0x33, count: 20)
    let piecesRoot = Data(repeating: 0x44, count: 32)
    let leafMeta = bencodeDict([
      ("length", bencodeInt(length)),
      ("pieces root", bencodeBytes(piecesRoot)),
    ])
    let fileTree = bencodeDict([(name, bencodeDict([("", leafMeta)]))])
    let infoData = bencodeDict([
      ("file tree", fileTree),
      ("length", bencodeInt(length)),
      ("meta version", bencodeInt(2)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(pieces)),
      ("private", bencodeInt(isPrivate ? 1 : 0)),
    ])
    let v1 = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let v2 = SHA256.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let rootData = bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ])
    return (rootData, v1, v2)
  }

  private static func makeTorrentModel(
    id: TorrentID,
    name: String,
    trackerHost: String = "tracker.example",
    isPrivate: Bool = true,
    isPrivateUnknown: Bool = false,
    downloadDir: String = "/data/downloads",
    labels: [String] = ["pt"],
    category: String? = "movies",
    wireID: Int? = 1
  ) -> Torrent {
    Torrent(
      id: id,
      transmissionID: wireID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2048,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://\(trackerHost)/announce",
          scrape: "",
          host: trackerHost,
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 0,
          lastAnnouncePeerCount: 5,
          nextAnnounceTime: 0,
          seederCount: 5,
          leecherCount: 0,
          downloadCount: 10,
          hasAnnounced: true,
          announceState: 0
        )
      ],
      labels: labels,
      category: category,
      autoManaged: true,
      hashString: id.rawValue,
      isPrivate: isPrivate,
      isPrivateUnknown: isPrivateUnknown
    )
  }

  private static func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue383-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  // MARK: - 100-Task Synthetic Archive & Offline Recovery

  @Test("100-task archive saves 80 validated, 15 inventory-only, 5 conflicts offline")
  func hundredTaskArchiveOfflineRoundTrip() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let recoveryDir = tempDir.appendingPathComponent("recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)

    var torrents: [Torrent] = []
    var explicitCandidates: [String: [ValidatedTorrentCandidate]] = [:]
    var evidence: [String: TaskTrackerEvidence] = [:]
    var expectedBytesByID: [String: Data] = [:]

    // 80 validated originals
    for idx in 0..<80 {
      let announce = "https://tracker.example/announce?passkey=SECRET_\(idx)"
      let built = Self.makeV1Torrent(
        name: "task-\(idx).mkv",
        announce: announce,
        pieceSeed: UInt8(idx & 0xFF)
      )
      let tid = TorrentID(built.infoHashV1)
      torrents.append(
        Self.makeTorrentModel(id: tid, name: "task-\(idx).mkv", wireID: idx + 1)
      )
      let candidate = try TaskMetadataValidator.validateCandidate(
        data: built.data,
        suggestedFilename: "task-\(idx).torrent",
        provenance: .qbittorrentExport
      )
      explicitCandidates[tid.rawValue] = [candidate]
      evidence[tid.rawValue] = TaskTrackerEvidence(
        isPrivate: true,
        sanitizedHosts: ["tracker.example"],
        announceSetFingerprint: TaskMetadataValidator.computeAnnounceSetFingerprint(
          urls: [announce]
        )
      )
      expectedBytesByID[tid.rawValue] = built.data
    }

    // 15 inventory-only rows
    for idx in 80..<95 {
      let built = Self.makeV1Torrent(
        name: "inv-\(idx).mkv",
        pieceSeed: UInt8(idx & 0xFF)
      )
      let tid = TorrentID(built.infoHashV1)
      torrents.append(
        Self.makeTorrentModel(id: tid, name: "inv-\(idx).mkv", wireID: idx + 1)
      )
    }

    // 5 conflicting rows (two distinct announce passkeys for same infohash)
    for idx in 95..<100 {
      let a = Self.makeV1Torrent(
        name: "conflict-\(idx).mkv",
        announce: "https://tracker.example/announce?passkey=OLD_\(idx)",
        pieceSeed: UInt8(idx & 0xFF)
      )
      let b = Self.makeV1Torrent(
        name: "conflict-\(idx).mkv",
        announce: "https://tracker.example/announce?passkey=NEW_\(idx)",
        pieceSeed: UInt8(idx & 0xFF)
      )
      let tid = TorrentID(a.infoHashV1)
      torrents.append(
        Self.makeTorrentModel(id: tid, name: "conflict-\(idx).mkv", wireID: idx + 1)
      )
      explicitCandidates[tid.rawValue] = [
        try TaskMetadataValidator.validateCandidate(
          data: a.data,
          suggestedFilename: "a-\(idx).torrent",
          provenance: .approvedMetadataFolder
        ),
        try TaskMetadataValidator.validateCandidate(
          data: b.data,
          suggestedFilename: "b-\(idx).torrent",
          provenance: .approvedMetadataFolder
        ),
      ]
    }

    let preview = TaskMetadataArchiveService.previewCapture(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: torrents,
      scope: .server,
      includeValidatedOriginals: true
    )
    #expect(preview.expectedTaskCount == 100)
    #expect(preview.warnings.contains(.originalsMayContainCredentials))

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: torrents.map(\.id),
      sourceEvidenceByTaskID: evidence,
      explicitCandidatesByTaskID: explicitCandidates
    )
    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: torrents,
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )

    #expect(payload.schemaVersion == 1)
    #expect(payload.isComplete)
    #expect(payload.counts.selectedCount == 100)
    #expect(payload.counts.validatedOriginalsCount == 80)
    #expect(payload.counts.inventoryOnlyCount == 15)
    #expect(payload.counts.conflictCount == 5)
    #expect(payload.counts.skippedCount == 0)

    let storage = TaskMetadataArchiveStorage(
      directoryURL: tempDir.appendingPathComponent("backups", isDirectory: true)
    )
    let index = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )
    let archiveURL = try #require(storage.activeArchiveURL())
    #expect(index.counts == payload.counts)

    // Reopen offline and verify counts and byte-for-byte recovery.
    let reopened = try TaskMetadataArchiveService.openAndValidateOffline(
      at: archiveURL,
      password: Self.testPassword
    )
    #expect(reopened.header.archiveType == EncryptedArchiveContainer.taskArchiveType)
    #expect(reopened.payload.counts.selectedCount == 100)
    #expect(reopened.payload.counts.validatedOriginalsCount == 80)
    #expect(reopened.payload.counts.inventoryOnlyCount == 15)
    #expect(reopened.payload.counts.conflictCount == 5)

    let recoveryResult = try TaskMetadataArchiveService.recoverValidatedOriginals(
      from: reopened,
      taskIDs: Set(expectedBytesByID.keys),
      destinationDirectory: recoveryDir,
      acknowledgePlaintextCredentials: true
    )
    #expect(recoveryResult.recoveredFiles.count == 80)
    #expect(recoveryResult.warnings.contains(.plaintextCredentialsOnDisk))

    for (idx, fileURL) in recoveryResult.recoveredFiles.enumerated() {
      let actual = try Data(contentsOf: fileURL)
      let parsed = try TaskMetadataValidator.validateCandidate(
        data: actual,
        suggestedFilename: fileURL.lastPathComponent,
        provenance: .explicitFileSelection
      )
      let hash = try #require(parsed.infoHashV1)
      #expect(actual == expectedBytesByID[hash], "Mismatch at index \(idx)")
      let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
      let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
      #expect(perms == 0o600)
    }

    // Verify no passkey leaked into manifest metadata or resolution reasons.
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let manifestJSON = String(
      data: try encoder.encode(reopened.payload.tasks),
      encoding: .utf8
    )
    #expect(manifestJSON?.contains("SECRET_") == false)
    let resolutionsJSON = String(
      data: try encoder.encode(reopened.payload.resolutions),
      encoding: .utf8
    )
    #expect(resolutionsJSON?.contains("SECRET_") == false)
  }

  // MARK: - Container Isolation & Tamper Rejection

  @Test("Settings archive never opens as task archive and damaged archive is rejected")
  func archiveTypeIsolationAndTamperDetection() throws {
    let settingsSealed = try EncryptedArchiveContainer.seal(
      plaintext: Data("{}".utf8),
      password: Self.testPassword,
      archiveType: EncryptedArchiveContainer.settingsBackupArchiveType,
      iterations: Self.testIterations
    )

    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.openAndValidateOffline(
        data: settingsSealed,
        password: Self.testPassword
      )
    }

    let v1 = Self.makeV1Torrent(name: "sample.iso")
    let torrent = Self.makeTorrentModel(id: TorrentID(v1.infoHashV1), name: "sample.iso")
    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false
    )
    let taskSealed = try TaskMetadataArchiveService.seal(
      payload: payload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )

    #expect(throws: SettingsBackupError.unexpectedArchiveType("task-metadata-backup")) {
      _ = try EncryptedArchiveContainer.open(
        taskSealed,
        password: Self.testPassword,
        expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
      )
    }

    var tampered = taskSealed
    let flipIndex = tampered.count - 1
    tampered[flipIndex] ^= 0xFF
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.openAndValidateOffline(
        data: tampered,
        password: Self.testPassword
      )
    }

    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.openAndValidateOffline(
        data: taskSealed,
        password: "wrong-password"
      )
    }
  }

  // MARK: - Identity, v1/v2/Hybrid & Tracker Rotation Checks

  @Test("Resolves v1, pure v2, and hybrid aliases and rejects fallback numeric IDs")
  func identityAndHybridResolution() async throws {
    let v1 = Self.makeV1Torrent(name: "v1.bin")
    let v2 = Self.makePureV2Torrent(name: "v2.bin")
    let hybrid = Self.makeHybridTorrent(name: "hybrid.bin")

    let cV1 = try TaskMetadataValidator.validateCandidate(
      data: v1.data,
      suggestedFilename: "arbitrary-name-1.torrent",
      provenance: .approvedMetadataFolder
    )
    let cV2 = try TaskMetadataValidator.validateCandidate(
      data: v2.data,
      suggestedFilename: "arbitrary-name-2.torrent",
      provenance: .approvedMetadataFolder
    )
    let cHybrid = try TaskMetadataValidator.validateCandidate(
      data: hybrid.data,
      suggestedFilename: "hybrid.torrent",
      provenance: .approvedMetadataFolder
    )

    let results = try await TaskMetadataResolver.resolve(
      taskIDs: [
        TorrentID(v1.infoHashV1),
        TorrentID(v2.infoHashV2),
        TorrentID(hybrid.infoHashV1),
        TorrentID(hybrid.infoHashV2),
        TorrentID.fallback(transmissionID: 42),
      ],
      explicitCandidatesByTaskID: [
        v1.infoHashV1: [cV1],
        v2.infoHashV2: [cV2],
        hybrid.infoHashV1: [cHybrid],
        hybrid.infoHashV2: [cHybrid],
      ]
    )

    #expect(results.count == 5)
    #expect(results[0].result.status == .validated)
    #expect(results[0].result.confirmation == .structurallyValid)
    #expect(results[1].result.status == .validated)
    #expect(results[1].result.infoHashV2 == v2.infoHashV2)
    #expect(results[2].result.status == .validated)
    #expect(results[2].result.infoHashV1 == hybrid.infoHashV1)
    #expect(results[2].result.infoHashV2 == hybrid.infoHashV2)
    #expect(results[3].result.status == .validated)
    #expect(results[4].result.status == .unresolvedIdentity)
  }

  @Test("Detects rotated passkey and private flag mismatch with unchanged infohash")
  func trackerAndPrivateMismatch() async throws {
    let oldAnnounce = "https://tracker.example/announce?passkey=OLDPASSKEY"
    let newAnnounce = "https://tracker.example/announce?passkey=NEWPASSKEY"
    let built = Self.makeV1Torrent(name: "rotated.mkv", announce: oldAnnounce, isPrivate: true)
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "rotated.torrent",
      provenance: .approvedMetadataFolder
    )

    let rotatedEvidence = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: TaskMetadataValidator.computeAnnounceSetFingerprint(
        urls: [newAnnounce]
      )
    )
    let rotatedResult = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(built.infoHashV1)],
      sourceEvidenceByTaskID: [built.infoHashV1: rotatedEvidence],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )
    #expect(rotatedResult.first?.result.status == .trackerMismatch)
    #expect(rotatedResult.first?.result.reason.contains("OLDPASSKEY") == false)
    #expect(rotatedResult.first?.result.reason.contains("NEWPASSKEY") == false)

    let privateMismatchEvidence = TaskTrackerEvidence(
      isPrivate: false,
      sanitizedHosts: ["tracker.example"]
    )
    let privateResult = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(built.infoHashV1)],
      sourceEvidenceByTaskID: [built.infoHashV1: privateMismatchEvidence],
      explicitCandidatesByTaskID: [built.infoHashV1: [candidate]]
    )
    #expect(privateResult.first?.result.status == .trackerMismatch)
  }

  // MARK: - Mixed Folder Scanner & Unavailable Storage

  @Test("Mixed folder scan deduplicates copies, keeps conflicts, skips corrupt/resume files")
  func mixedFolderScanAndUnavailableRoot() throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let metaDir = tempDir.appendingPathComponent("torrents", isDirectory: true)
    try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
    let missingDir = tempDir.appendingPathComponent("unmounted-nas", isDirectory: true)

    let good = Self.makeV1Torrent(name: "good.bin", pieceSeed: 0x11)
    let conflictA = Self.makeV1Torrent(
      name: "conf.bin",
      announce: "https://a.example/announce?passkey=1",
      pieceSeed: 0x22
    )
    let conflictB = Self.makeV1Torrent(
      name: "conf.bin",
      announce: "https://b.example/announce?passkey=2",
      pieceSeed: 0x22
    )

    try good.data.write(to: metaDir.appendingPathComponent("random-name.torrent"))
    try good.data.write(to: metaDir.appendingPathComponent("\(good.infoHashV1).torrent"))
    try conflictA.data.write(to: metaDir.appendingPathComponent("variant-1.torrent"))
    try conflictB.data.write(to: metaDir.appendingPathComponent("variant-2.torrent"))
    try Data("not-bencode".utf8).write(to: metaDir.appendingPathComponent("corrupt.torrent"))
    try Data("resume".utf8).write(to: metaDir.appendingPathComponent("orphan.fastresume"))
    try Data("notes".utf8).write(to: metaDir.appendingPathComponent("readme.txt"))

    let index = try TaskMetadataFolderScanner.scan(metadataRoots: [metaDir, missingDir])
    #expect(index.scannedRootCount == 1)
    #expect(index.hasUnavailableCoverage)
    #expect(index.unavailableRoots == ["unmounted-nas"])
    #expect(index.uniqueValidCount == 3)
    #expect(index.duplicateFileCount == 1)
    #expect(index.corruptFileCount == 1)
    #expect(index.resumeOnlyCount == 1)
    #expect(index.unrelatedFileCount == 1)
    #expect(index.candidatesByIdentity[good.infoHashV1]?.count == 1)
    #expect(index.candidatesByIdentity[conflictA.infoHashV1]?.count == 2)
  }

  // MARK: - Partial Capture Preservation

  @Test("Incomplete capture or empty poll never replaces last verified generation")
  func incompleteCapturePreservesLastVerified() throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let storage = TaskMetadataArchiveStorage(
      directoryURL: tempDir.appendingPathComponent("store", isDirectory: true)
    )
    let v1 = Self.makeV1Torrent(name: "stable.bin")
    let torrent = Self.makeTorrentModel(id: TorrentID(v1.infoHashV1), name: "stable.bin")
    let completePayload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false
    )
    let firstRecord = try storage.writeAndVerifyGeneration(
      payload: completePayload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )

    let partialPayload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false,
      incompleteReasons: ["Source changed during capture."]
    )
    #expect(throws: TaskArchiveError.self) {
      _ = try storage.writeAndVerifyGeneration(
        payload: partialPayload,
        password: Self.testPassword,
        iterations: Self.testIterations
      )
    }

    let emptyPayload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [],
      scope: .server,
      includeValidatedOriginals: false
    )
    #expect(throws: TaskArchiveError.self) {
      _ = try storage.writeAndVerifyGeneration(
        payload: emptyPayload,
        password: Self.testPassword,
        iterations: Self.testIterations
      )
    }

    #expect(storage.loadIndex() == firstRecord)
  }

  // MARK: - Recovery Safety Checks

  @Test("Recovery enforces ack, rejects watch folders, blocks overwrite, sanitizes filenames")
  func recoverySafetyGuards() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let watchDir = tempDir.appendingPathComponent("watch", isDirectory: true)
    let safeDir = tempDir.appendingPathComponent("safe-out", isDirectory: true)
    let symlinkToWatch = tempDir.appendingPathComponent("watch-link", isDirectory: true)
    try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: symlinkToWatch, withDestinationURL: watchDir)

    let v1 = Self.makeV1Torrent(name: "evil.mkv")
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: v1.data,
      suggestedFilename: "../../etc/evil.torrent",
      provenance: .qbittorrentExport
    )
    #expect(candidate.suggestedFilename == "evil.torrent")

    let torrent = Self.makeTorrentModel(id: TorrentID(v1.infoHashV1), name: "evil.mkv")
    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrent.id],
      explicitCandidatesByTaskID: [v1.infoHashV1: [candidate]]
    )
    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    let sealed = try TaskMetadataArchiveService.seal(
      payload: payload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )
    let opened = try TaskMetadataArchiveService.openAndValidateOffline(
      data: sealed,
      password: Self.testPassword
    )

    #expect(throws: TaskArchiveError.plaintextWarningNotAcknowledged) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [v1.infoHashV1],
        destinationDirectory: safeDir,
        acknowledgePlaintextCredentials: false
      )
    }

    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [v1.infoHashV1],
        destinationDirectory: symlinkToWatch,
        acknowledgePlaintextCredentials: true,
        knownWatchFolders: [watchDir]
      )
    }

    let firstRecovery = try TaskMetadataArchiveService.recoverValidatedOriginals(
      from: opened,
      taskIDs: [v1.infoHashV1],
      destinationDirectory: safeDir,
      acknowledgePlaintextCredentials: true,
      knownWatchFolders: [watchDir]
    )
    #expect(firstRecovery.recoveredFiles.count == 1)
    #expect(firstRecovery.recoveredFiles[0].lastPathComponent == "evil.torrent")

    // Second recovery must refuse to overwrite existing file.
    #expect(throws: TaskArchiveError.destinationFileExists("evil.torrent")) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [v1.infoHashV1],
        destinationDirectory: safeDir,
        acknowledgePlaintextCredentials: true,
        knownWatchFolders: [watchDir]
      )
    }
  }

  // MARK: - qBittorrent Export & Transmission torrentFile RPC

  private struct MockTransport: RPCTransport {
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      try await handler(request)
    }
  }

  @Test("qBittorrent export validates bencode and rejects HTML/magnet/403/404")
  func qbittorrentExportValidation() async throws {
    let v1 = Self.makeV1Torrent(name: "qbt-export.mkv")
    let profile = ServerProfile(
      id: UUID(),
      name: "Mock qBT",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      engine: .qbittorrent
    )

    // Valid bencode export
    let validBackend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        #expect(url.path == "/api/v2/torrents/export")
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/x-bittorrent"]
          )
        )
        return (v1.data, response)
      }
    )
    let validResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(v1.infoHashV1)],
      backend: validBackend
    )
    #expect(validResolved.first?.result.status == .validated)
    #expect(validResolved.first?.candidate?.rawData == v1.data)

    // HTML web page must be rejected as unsupportedFormat
    let htmlBackend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/html"]
          )
        )
        return (Data("<!DOCTYPE html><html>Login</html>".utf8), response)
      }
    )
    let htmlResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(v1.infoHashV1)],
      backend: htmlBackend
    )
    #expect(htmlResolved.first?.result.status == .unsupportedFormat)

    // Magnet URI must be rejected as unsupportedFormat
    let magnetBackend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let response = try #require(
          HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        )
        return (Data("magnet:?xt=urn:btih:\(v1.infoHashV1)".utf8), response)
      }
    )
    let magnetResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(v1.infoHashV1)],
      backend: magnetBackend
    )
    #expect(magnetResolved.first?.result.status == .unsupportedFormat)

    // HTTP 403 denied
    let deniedBackend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let response = try #require(
          HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
        )
        return (Data("Forbidden".utf8), response)
      }
    )
    let deniedResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(v1.infoHashV1)],
      backend: deniedBackend
    )
    #expect(deniedResolved.first?.result.status == .unavailableSource)

    // HTTP 404 missing
    let missingBackend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let response = try #require(
          HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)
        )
        return (Data("Not Found".utf8), response)
      }
    )
    let missingResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(v1.infoHashV1)],
      backend: missingBackend
    )
    #expect(missingResolved.first?.result.status == .needsOriginalFile)
  }

  @Test("Transmission getTorrentFilePaths decodes torrentFile and torrent_file safely")
  func transmissionTorrentFilePaths() async throws {
    let v1 = Self.makeV1Torrent(name: "tx.mkv")
    let profile = ServerProfile(
      id: UUID(),
      name: "Mock TX",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      engine: .transmission
    )
    let json = """
      {
        "result": "success",
        "arguments": {
          "torrents": [
            {
              "id": 7,
              "hashString": "\(v1.infoHashV1)",
              "torrent_file": "/remote/nas/config/torrents/abc.torrent"
            }
          ]
        }
      }
      """
    let client = TransmissionRPCClient(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["X-Transmission-Session-Id": "mock-session-1"]
          )
        )
        return (Data(json.utf8), response)
      }
    )
    let paths = try await client.getTorrentFilePaths(ids: [TorrentID(v1.infoHashV1)])
    #expect(paths[TorrentID(v1.infoHashV1)] == "/remote/nas/config/torrents/abc.torrent")
  }

  // MARK: - Round 1 Security & Edge-Case Regression Tests

  @Test("Sanitize filename strips traversal from fallbackStem and rejects crafted archive")
  func craftedFallbackStemAndArchiveIntegrityRejected() throws {
    let overlong = String(repeating: "a", count: 220) + ".torrent"
    let sanitized = TaskMetadataValidator.sanitizeFilename(
      overlong,
      fallbackStem: "../../escaped"
    )
    #expect(!sanitized.contains("/"))
    #expect(!sanitized.contains(".."))
    #expect(sanitized == "escaped.torrent")

    let dotStem = TaskMetadataValidator.sanitizeFilename("", fallbackStem: "..")
    #expect(dotStem == "torrent.torrent")

    let v1 = Self.makeV1Torrent(name: "safe.mkv")
    let sha = TaskMetadataValidator.sha256Hex(v1.data)
    let craftedOriginal = EmbeddedOriginalTorrent(
      taskID: v1.infoHashV1,
      sha256Hex: sha,
      infoHashV1: "../../escaped",
      infoHashV2: nil,
      suggestedFilename: overlong,
      rawData: v1.data
    )
    let record = TaskMetadataRecord(
      taskID: v1.infoHashV1,
      infoHashV1: v1.infoHashV1,
      infoHashV2: nil,
      wireID: 1,
      name: "safe.mkv",
      downloadDir: "/data",
      fileNames: [],
      totalSize: 1024,
      labels: [],
      category: nil,
      autoManaged: nil,
      limits: nil,
      isPrivate: true,
      sanitizedTrackerHosts: ["tracker.example"],
      provenance: .qbittorrentExport,
      status: .validatedOriginal,
      confirmation: .independentlyConfirmed,
      embeddedOriginalSHA256: sha
    )
    let payload = TaskArchivePayload(
      sourceEngine: "qbittorrent",
      sourceVersion: "5.0.0",
      capturedAt: Date(),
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
      originals: [craftedOriginal],
      resolutions: []
    )
    #expect(throws: TaskArchiveError.self) {
      try TaskMetadataArchiveService.validatePayload(payload)
    }
  }

  @Test("Resolver normalizes uppercase keys and rejects trailing bencode bytes")
  func uppercaseKeysAndStrictBencode() async throws {
    let oldAnnounce = "https://tracker.example/announce?passkey=OLD"
    let newAnnounce = "https://tracker.example/announce?passkey=NEW"
    let built = Self.makeV1Torrent(name: "case.mkv", announce: oldAnnounce)
    let upperKey = built.infoHashV1.uppercased()
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: built.data,
      suggestedFilename: "case.torrent",
      provenance: .approvedMetadataFolder
    )
    let evidence = TaskTrackerEvidence(
      isPrivate: true,
      sanitizedHosts: ["tracker.example"],
      announceSetFingerprint: TaskMetadataValidator.computeAnnounceSetFingerprint(
        urls: [newAnnounce]
      )
    )
    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [TorrentID(built.infoHashV1)],
      sourceEvidenceByTaskID: [upperKey: evidence],
      explicitCandidatesByTaskID: [upperKey: [candidate]]
    )
    #expect(resolved.first?.result.status == .trackerMismatch)

    // Trailing garbage bytes after root dictionary must be rejected.
    var withTrailing = built.data
    withTrailing.append(contentsOf: Data("extra".utf8))
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: withTrailing,
        suggestedFilename: "trailing.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    // maxTotalBytes must be enforced in resolve across multiple items without overflow.
    let second = Self.makeV1Torrent(name: "case2.mkv", announce: oldAnnounce, pieceSeed: 0x77)
    let secondCandidate = try TaskMetadataValidator.validateCandidate(
      data: second.data,
      suggestedFilename: "case2.torrent",
      provenance: .approvedMetadataFolder
    )
    let smallOptions = TaskMetadataResolutionOptions(
      maxItemBytes: max(built.data.count, second.data.count),
      maxTotalBytes: built.data.count
    )
    await #expect(throws: TaskArchiveError.self) {
      _ = try await TaskMetadataResolver.resolve(
        taskIDs: [TorrentID(built.infoHashV1), TorrentID(second.infoHashV1)],
        explicitCandidatesByTaskID: [
          built.infoHashV1: [candidate],
          second.infoHashV1: [secondCandidate],
        ],
        options: smallOptions
      )
    }
  }

  @Test("Recovery pre-validates targets, handles case-variant watch folder, rejects missing IDs")
  func recoveryAtomicityAndCaseInsensitiveWatchFolder() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let watchLower = tempDir.appendingPathComponent("watch", isDirectory: true)
    let watchUpper = tempDir.appendingPathComponent("Watch", isDirectory: true)
    let safeDir = tempDir.appendingPathComponent("safe-out", isDirectory: true)
    try FileManager.default.createDirectory(at: watchLower, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true)

    let a = Self.makeV1Torrent(name: "first.mkv", pieceSeed: 0x01)
    let b = Self.makeV1Torrent(name: "second.mkv", pieceSeed: 0x02)
    let ca = try TaskMetadataValidator.validateCandidate(
      data: a.data,
      suggestedFilename: "first.torrent",
      provenance: .qbittorrentExport
    )
    let cb = try TaskMetadataValidator.validateCandidate(
      data: b.data,
      suggestedFilename: "second.torrent",
      provenance: .qbittorrentExport
    )
    let torrents = [
      Self.makeTorrentModel(id: TorrentID(a.infoHashV1), name: "first.mkv", wireID: 1),
      Self.makeTorrentModel(id: TorrentID(b.infoHashV1), name: "second.mkv", wireID: 2),
    ]
    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: torrents.map(\.id),
      explicitCandidatesByTaskID: [a.infoHashV1: [ca], b.infoHashV1: [cb]]
    )
    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: torrents,
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    let sealed = try TaskMetadataArchiveService.seal(
      payload: payload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )
    let opened = try TaskMetadataArchiveService.openAndValidateOffline(
      data: sealed,
      password: Self.testPassword
    )

    // Case-variant watch folder rejected on case-insensitive APFS.
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [a.infoHashV1],
        destinationDirectory: watchUpper,
        acknowledgePlaintextCredentials: true,
        knownWatchFolders: [watchLower]
      )
    }

    // Requesting a missing taskID fails closed.
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [String(repeating: "f", count: 40)],
        destinationDirectory: safeDir,
        acknowledgePlaintextCredentials: true
      )
    }

    // Pre-existing second file prevents writing the first file.
    try Data("existing".utf8).write(to: safeDir.appendingPathComponent("second.torrent"))
    #expect(throws: TaskArchiveError.destinationFileExists("second.torrent")) {
      _ = try TaskMetadataArchiveService.recoverValidatedOriginals(
        from: opened,
        taskIDs: [a.infoHashV1, b.infoHashV1],
        destinationDirectory: safeDir,
        acknowledgePlaintextCredentials: true
      )
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: safeDir.appendingPathComponent("first.torrent").path
      ))
  }

  @Test("Empty server capture is marked incomplete and unresolved inventory is rejected")
  func emptyServerCaptureAndConfirmationAlignment() {
    let empty = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [],
      scope: .server,
      includeValidatedOriginals: false
    )
    #expect(!empty.isComplete)
    #expect(!empty.incompleteReasons.isEmpty)

    let v1 = Self.makeV1Torrent(name: "inv.bin")
    let torrent = Self.makeTorrentModel(id: TorrentID(v1.infoHashV1), name: "inv.bin")
    let inv = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false
    )
    #expect(inv.tasks.first?.confirmation == .rejected)
    #expect(inv.resolutions.first?.confirmation == .rejected)
  }

  @Test("Round 2 regressions: export maxTotalBytes throws, corrupt hybrid tree rejected")
  func round2Regressions() async throws {
    let a = Self.makeV1Torrent(name: "exp-a.mkv", pieceSeed: 0x31)
    let b = Self.makeV1Torrent(name: "exp-b.mkv", pieceSeed: 0x32)
    let profile = ServerProfile(
      id: UUID(),
      name: "Mock qBT",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(
      profile: profile,
      transport: MockTransport { request in
        let url = try #require(request.url)
        let body = url.query?.contains(a.infoHashV1) == true ? a.data : b.data
        let response = try #require(
          HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/x-bittorrent"]
          )
        )
        return (body, response)
      }
    )
    let tightOptions = TaskMetadataResolutionOptions(
      maxItemBytes: max(a.data.count, b.data.count),
      maxTotalBytes: a.data.count
    )
    await #expect(throws: TaskArchiveError.self) {
      _ = try await TaskMetadataResolver.resolve(
        taskIDs: [TorrentID(a.infoHashV1), TorrentID(b.infoHashV1)],
        backend: backend,
        options: tightOptions
      )
    }

    // Hybrid torrent with path-traversal entry in info["file tree"] must be rejected.
    let pieces = Data(repeating: 0x33, count: 20)
    let badTree = Self.bencodeDict([("..", Self.bencodeDict([("", Self.bencodeDict([]))]))])
    let badInfo = Self.bencodeDict([
      ("file tree", badTree),
      ("length", Self.bencodeInt(16_384)),
      ("meta version", Self.bencodeInt(2)),
      ("name", Self.bencodeString("bad-hybrid.bin")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(pieces)),
      ("private", Self.bencodeInt(1)),
    ])
    let badHybrid = Self.bencodeDict([
      ("announce", Self.bencodeString("https://tracker.example/announce")),
      ("info", badInfo),
    ])
    #expect(throws: TaskArchiveError.self) {
      _ = try TaskMetadataValidator.validateCandidate(
        data: badHybrid,
        suggestedFilename: "bad-hybrid.torrent",
        provenance: .approvedMetadataFolder
      )
    }

    // Inventory-only capture of a validated resolution aligns confirmation to .rejected.
    let candidate = try TaskMetadataValidator.validateCandidate(
      data: a.data,
      suggestedFilename: "exp-a.torrent",
      provenance: .qbittorrentExport
    )
    let torrent = Self.makeTorrentModel(id: TorrentID(a.infoHashV1), name: "exp-a.mkv")
    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrent.id],
      explicitCandidatesByTaskID: [a.infoHashV1: [candidate]]
    )
    let invOnly = TaskMetadataArchiveService.capturePayload(
      engineKind: .qbittorrent,
      sourceVersion: "5.0.0",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false,
      resolvedEntries: resolved
    )
    #expect(invOnly.tasks.first?.status == .inventoryOnly)
    #expect(invOnly.tasks.first?.confirmation == .rejected)
    #expect(invOnly.resolutions.first?.confirmation == .rejected)
  }
}
