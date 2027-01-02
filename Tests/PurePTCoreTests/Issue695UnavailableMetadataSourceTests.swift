import CryptoKit
import Darwin
import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue 695 Unavailable Metadata Source")
struct Issue695UnavailableMetadataSourceTests {
  private static let testIterations = 10_000
  private static let testPassword = "synthetic-issue-695-passphrase"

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

  private static func makeV1Torrent(
    name: String,
    announce: String = "https://tracker.example/announce?passkey=TESTKEY695",
    length: Int64 = 1024,
    pieceLength: Int64 = 16_384,
    pieceSeed: UInt8 = 0x42
  ) -> (data: Data, infoHashV1: String) {
    let pieceCount = max(1, Int(1 + (length - 1) / pieceLength))
    let pieces = Data(repeating: pieceSeed, count: pieceCount * 20)
    let infoData = bencodeDict([
      ("length", bencodeInt(length)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(pieces)),
      ("private", bencodeInt(1)),
    ])
    let hash = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let root = bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ])
    return (root, hash)
  }

  private static func makeTorrentModel(id: TorrentID, name: String) -> Torrent {
    Torrent(
      id: id,
      transmissionID: 1,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1024,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example/announce?passkey=TESTKEY695",
          host: "https://tracker.example",
          tier: 0
        )
      ],
      labels: ["archive-test"],
      isPrivate: true
    )
  }

  private static func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue695-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("Unavailable metadata source preserves last verified archive with incomplete reason")
  func unavailableSourcePreservesLastVerifiedArchive() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let metaDir = tempDir.appendingPathComponent("mounted-meta", isDirectory: true)
    let storeDir = tempDir.appendingPathComponent("archive-store", isDirectory: true)
    try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)

    let built = Self.makeV1Torrent(name: "verified.bin")
    let torrentURL = metaDir.appendingPathComponent("\(built.infoHashV1).torrent")
    try built.data.write(to: torrentURL)

    let torrentID = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: torrentID, name: "verified.bin")
    let evidence = [
      built.infoHashV1: TaskTrackerEvidence(
        isPrivate: true,
        sanitizedHosts: ["tracker.example"]
      )
    ]

    let storage = TaskMetadataArchiveStorage(directoryURL: storeDir)

    // 1. Mounted source produces a complete capture with the validated original.
    let mountedIndex = try TaskMetadataFolderScanner.scan(metadataRoots: [metaDir])
    let mountedResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      sourceEvidenceByTaskID: evidence,
      folderIndex: mountedIndex
    )
    #expect(mountedResolved.first?.result.status == .validated)

    let firstPayload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: mountedResolved
    )
    #expect(firstPayload.isComplete)
    #expect(firstPayload.incompleteReasons.isEmpty)
    #expect(firstPayload.counts.validatedOriginalsCount == 1)

    let firstRecord = try storage.writeAndVerifyGeneration(
      payload: firstPayload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )

    // 2. Unmount / remove the only configured metadata folder and capture again.
    try FileManager.default.removeItem(at: metaDir)

    let unmountedIndex = try TaskMetadataFolderScanner.scan(metadataRoots: [metaDir])
    #expect(unmountedIndex.scannedRootCount == 0)
    #expect(unmountedIndex.hasUnavailableCoverage)

    let unmountedResolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      sourceEvidenceByTaskID: evidence,
      folderIndex: unmountedIndex
    )
    #expect(unmountedResolved.first?.result.status == .unavailableSource)

    let unavailablePayload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: unmountedResolved
    )
    #expect(!unavailablePayload.isComplete)
    #expect(!unavailablePayload.incompleteReasons.isEmpty)
    #expect(
      unavailablePayload.incompleteReasons.contains {
        $0.contains("unavailable metadata source")
      }
    )
    #expect(unavailablePayload.counts.validatedOriginalsCount == 0)
    #expect(unavailablePayload.counts.inventoryOnlyCount == 1)

    do {
      _ = try storage.writeAndVerifyGeneration(
        payload: unavailablePayload,
        password: Self.testPassword,
        iterations: Self.testIterations
      )
      Issue.record("Expected incompleteCapture error when metadata source is unavailable.")
    } catch let error as TaskArchiveError {
      guard case .incompleteCapture(let detail) = error else {
        Issue.record("Expected incompleteCapture, got \(error).")
        return
      }
      #expect(detail.contains("unavailable metadata source"))
    }

    // Prior generation remains current and retains the validated original.
    #expect(storage.loadIndex() == firstRecord)
    let activeURL = try #require(storage.activeArchiveURL())
    let opened = try TaskMetadataArchiveService.openAndValidateOffline(
      at: activeURL,
      password: Self.testPassword
    )
    #expect(opened.payload.counts.validatedOriginalsCount == 1)
    #expect(opened.payload.originals.count == 1)
  }

  @Test("Intentional inventory-only capture stays complete even when source is unavailable")
  func intentionalInventoryOnlyCaptureRemainsComplete() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let missingDir = tempDir.appendingPathComponent("unmounted-nas", isDirectory: true)
    let storeDir = tempDir.appendingPathComponent("archive-store", isDirectory: true)

    let built = Self.makeV1Torrent(name: "inventory-only.bin")
    let torrentID = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: torrentID, name: "inventory-only.bin")

    let unmountedIndex = try TaskMetadataFolderScanner.scan(metadataRoots: [missingDir])
    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      folderIndex: unmountedIndex
    )
    #expect(resolved.first?.result.status == .unavailableSource)

    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: false,
      resolvedEntries: resolved
    )
    #expect(payload.isComplete)
    #expect(payload.incompleteReasons.isEmpty)
    #expect(payload.counts.inventoryOnlyCount == 1)
    #expect(payload.counts.validatedOriginalsCount == 0)

    let storage = TaskMetadataArchiveStorage(directoryURL: storeDir)
    let record = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: Self.testPassword,
      iterations: Self.testIterations
    )
    #expect(storage.loadIndex() == record)
  }

  @Test("Successful scan with no matching file stays distinct from unavailable source")
  func cleanScanMissRemainsComplete() async throws {
    let tempDir = try Self.makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let emptyMetaDir = tempDir.appendingPathComponent("empty-meta", isDirectory: true)
    try FileManager.default.createDirectory(at: emptyMetaDir, withIntermediateDirectories: true)

    let built = Self.makeV1Torrent(name: "missing-original.bin")
    let torrentID = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: torrentID, name: "missing-original.bin")

    let emptyIndex = try TaskMetadataFolderScanner.scan(metadataRoots: [emptyMetaDir])
    #expect(emptyIndex.scannedRootCount == 1)
    #expect(!emptyIndex.hasUnavailableCoverage)

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      folderIndex: emptyIndex
    )
    #expect(resolved.first?.result.status == .needsOriginalFile)

    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    #expect(payload.isComplete)
    #expect(payload.incompleteReasons.isEmpty)
    #expect(payload.counts.inventoryOnlyCount == 1)
  }

  @Test("Unreadable torrent file in readable root marks capture incomplete")
  func unreadableFileInReadableRootMarksCaptureIncomplete() async throws {
    guard geteuid() != 0 else { return }
    let tempDir = try Self.makeTempDirectory()
    let metaDir = tempDir.appendingPathComponent("readable-meta", isDirectory: true)
    try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)

    let built = Self.makeV1Torrent(name: "unreadable-file.bin")
    let torrentURL = metaDir.appendingPathComponent("\(built.infoHashV1).torrent")
    try built.data.write(to: torrentURL)
    defer {
      _ = Darwin.chmod(torrentURL.path, 0o600)
      try? FileManager.default.removeItem(at: tempDir)
    }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o000],
      ofItemAtPath: torrentURL.path
    )

    let torrentID = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: torrentID, name: "unreadable-file.bin")

    let index = try TaskMetadataFolderScanner.scan(metadataRoots: [metaDir])
    #expect(index.scannedRootCount == 1)
    #expect(index.readFailureCount > 0)

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      folderIndex: index
    )
    #expect(resolved.first?.result.status == .unavailableSource)

    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    #expect(!payload.isComplete)
    #expect(!payload.incompleteReasons.isEmpty)
  }

  @Test("Unreadable metadata root marks capture incomplete instead of clean miss")
  func unreadableRootMarksCaptureIncomplete() async throws {
    guard geteuid() != 0 else { return }
    let tempDir = try Self.makeTempDirectory()
    let lockedDir = tempDir.appendingPathComponent("locked-meta", isDirectory: true)
    try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
    defer {
      _ = Darwin.chmod(lockedDir.path, 0o700)
      try? FileManager.default.removeItem(at: tempDir)
    }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o000],
      ofItemAtPath: lockedDir.path
    )

    let built = Self.makeV1Torrent(name: "locked.bin")
    let torrentID = TorrentID(built.infoHashV1)
    let torrent = Self.makeTorrentModel(id: torrentID, name: "locked.bin")

    let index = try TaskMetadataFolderScanner.scan(metadataRoots: [lockedDir])
    #expect(index.readFailureCount > 0)
    #expect(index.scannedRootCount == 0)
    #expect(index.hasUnavailableCoverage)

    let resolved = try await TaskMetadataResolver.resolve(
      taskIDs: [torrentID],
      folderIndex: index
    )
    #expect(resolved.first?.result.status == .unavailableSource)

    let payload = TaskMetadataArchiveService.capturePayload(
      engineKind: .transmission,
      sourceVersion: "4.0.5",
      tasks: [torrent],
      scope: .server,
      includeValidatedOriginals: true,
      resolvedEntries: resolved
    )
    #expect(!payload.isComplete)
    #expect(!payload.incompleteReasons.isEmpty)
  }
}
