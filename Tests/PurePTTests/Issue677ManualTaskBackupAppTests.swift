import CryptoKit
import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

@Suite("Issue 677 Manual Task Backup & Offline Recovery App Integration")
@MainActor
struct Issue677ManualTaskBackupAppTests {
  private static let testIterations = 10_000
  private static let testPassword = "synthetic-issue677-passphrase"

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
    host: String = "tracker.example.org",
    pieceSeed: UInt8 = 0xAB
  ) -> (data: Data, infoHashV1: String) {
    let length: Int64 = 2_048
    let pieceLength: Int64 = 16_384
    let pieces = Data(repeating: pieceSeed, count: 20)
    let infoData = bencodeDict([
      ("length", bencodeInt(length)),
      ("name", bencodeString(name)),
      ("piece length", bencodeInt(pieceLength)),
      ("pieces", bencodeBytes(pieces)),
      ("private", bencodeInt(1)),
    ])
    let hash = Insecure.SHA1.hash(data: infoData).map { String(format: "%02x", $0) }.joined()
    let announce = "https://\(host)/announce?passkey=TESTPASSKEY"
    let root = bencodeDict([
      ("announce", bencodeString(announce)),
      ("info", infoData),
    ])
    return (root, hash)
  }

  private static func makeTorrent(
    hash: String,
    index: Int,
    name: String,
    host: String = "tracker.example.org",
    result: String = "Unregistered torrent"
  ) -> Torrent {
    let announce = "https://\(host)/announce?passkey=TESTPASSKEY"
    return Torrent(
      id: TorrentID(hash),
      transmissionID: index,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_048,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 2_048,
      downloadedEver: 2_048,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: announce,
          host: host,
          lastAnnounceSucceeded: false,
          lastAnnounceResult: result,
          lastAnnounceTime: 1_700_000_000,
          hasAnnounced: true
        )
      ],
      isPrivate: true,
      secondsSeeding: 3_600
    )
  }

  private static func makeTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("Capture, reopen offline, recover one original, and verify cleanup coverage")
  func captureReopenRecoverAndVerifyCleanupCoverage() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue677-flow")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rootDir = try Self.makeTempDir(prefix: "issue677-root")
    defer { try? FileManager.default.removeItem(at: rootDir) }
    let archiveDir = rootDir.appendingPathComponent("archive", isDirectory: true)
    let sourceDir = rootDir.appendingPathComponent("sources", isDirectory: true)
    let recoveryDir = rootDir.appendingPathComponent("recovery", isDirectory: true)
    try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)

    let storage = TaskMetadataArchiveStorage(directoryURL: archiveDir)
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      taskArchiveStorage: storage
    )

    let fixture = Self.makeV1Torrent(name: "Ubuntu-Migration.iso")
    let torrent = Self.makeTorrent(
      hash: fixture.infoHashV1,
      index: 1,
      name: "Ubuntu-Migration.iso"
    )
    state.torrents = [torrent]

    let originalFileURL = sourceDir.appendingPathComponent("ubuntu.torrent")
    try fixture.data.write(to: originalFileURL)

    // 1. Preview capture reports expected count and warnings.
    let preview = state.previewTaskMetadataCapture(
      scope: .server,
      includeValidatedOriginals: true
    )
    #expect(preview.expectedTaskCount == 1)
    #expect(preview.warnings.contains(.archiveDoesNotProveRestore))
    #expect(preview.warnings.contains(.originalsMayContainCredentials))

    // 2. Resolve the explicit original torrent file.
    let resolvedResult = await state.resolveTaskMetadataOriginals(
      for: [torrent],
      explicitFileURLs: [originalFileURL]
    )
    let resolvedEntries: [TaskResolvedEntry]
    switch resolvedResult {
    case .success(let entries):
      resolvedEntries = entries
    case .failure(let error):
      Issue.record("Expected resolve success, got \(error)")
      return
    }
    #expect(resolvedEntries.count == 1)
    #expect(resolvedEntries[0].result.status == .validated)

    // 3. Capture and verify generation on disk.
    let captureResult = await state.captureTaskMetadataArchive(
      scope: .server,
      includeValidatedOriginals: true,
      password: Self.testPassword,
      resolvedEntries: resolvedEntries,
      iterations: Self.testIterations
    )
    switch captureResult {
    case .success(let record):
      #expect(record.counts.selectedCount == 1)
      #expect(record.counts.validatedOriginalsCount == 1)
      #expect(state.lastTaskArchiveIndex == record)
    case .failure(let error):
      Issue.record("Expected capture success, got \(error)")
      return
    }

    // 4. Reopen and validate offline with zero network access.
    let openResult = await state.openTaskMetadataArchiveOffline(password: Self.testPassword)
    let validation: TaskArchiveOfflineValidation
    switch openResult {
    case .success(let opened):
      validation = opened
    case .failure(let error):
      Issue.record("Expected offline open success, got \(error)")
      return
    }
    #expect(validation.payload.counts.validatedOriginalsCount == 1)
    #expect(validation.payload.originals.count == 1)

    // 5. Recover one validated original to an isolated private folder.
    let recoverResult = await state.recoverTaskArchiveOriginals(
      from: validation,
      taskIDs: [fixture.infoHashV1],
      destinationDirectory: recoveryDir,
      acknowledgePlaintextCredentials: true
    )
    switch recoverResult {
    case .success(let recovered):
      #expect(recovered.recoveredFiles.count == 1)
      #expect(recovered.warnings.contains(.plaintextCredentialsOnDisk))
      let recoveredBytes = try Data(contentsOf: recovered.recoveredFiles[0])
      #expect(recoveredBytes == fixture.data)
    case .failure(let error):
      Issue.record("Expected recovery success, got \(error)")
      return
    }

    // 6. Verify coverage in cleanup review upgrades missingCopy -> verifiedArchiveCopy
    //    without issuing any removal.
    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)
    let group = snapshot.groups[0]

    let baselinePreview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    #expect(baselinePreview.items.count == 1)
    #expect(baselinePreview.items[0].recoveryCoverage == .missingCopy)

    let coveredPreview = await state.applyTrackerCleanupArchiveValidation(
      validation,
      for: group
    )
    #expect(coveredPreview.items.count == 1)
    #expect(coveredPreview.items[0].recoveryCoverage.hasVerifiedOriginalCopy)
    #expect(coveredPreview.missingCoverageCount == 0)
    #expect(state.torrents.count == 1)
  }

  @Test("Recovery enforces plaintext acknowledgement and watch-folder rejection separately")
  func recoveryChecksPlaintextAndWatchFolder() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue677-checks")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rootDir = try Self.makeTempDir(prefix: "issue677-checks")
    defer { try? FileManager.default.removeItem(at: rootDir) }
    let archiveDir = rootDir.appendingPathComponent("archive", isDirectory: true)
    let sourceDir = rootDir.appendingPathComponent("sources", isDirectory: true)
    let watchDir = rootDir.appendingPathComponent("watch", isDirectory: true)
    let watchChildDir = watchDir.appendingPathComponent("nested", isDirectory: true)
    try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: watchChildDir, withIntermediateDirectories: true)

    let storage = TaskMetadataArchiveStorage(directoryURL: archiveDir)
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      taskArchiveStorage: storage
    )
    state.watchFolderSettings.folderPath = watchDir.path
    #expect(state.isWatchFolderRecoveryDestination(watchDir))
    #expect(state.isWatchFolderRecoveryDestination(watchChildDir))

    let fixture = Self.makeV1Torrent(name: "WatchCheck.mkv", pieceSeed: 0xCD)
    let torrent = Self.makeTorrent(hash: fixture.infoHashV1, index: 2, name: "WatchCheck.mkv")
    state.torrents = [torrent]

    let originalFileURL = sourceDir.appendingPathComponent("watchcheck.torrent")
    try fixture.data.write(to: originalFileURL)

    let resolvedResult = await state.resolveTaskMetadataOriginals(
      for: [torrent],
      explicitFileURLs: [originalFileURL]
    )
    guard case .success(let resolvedEntries) = resolvedResult else {
      Issue.record("Expected resolve success")
      return
    }
    let captureResult = await state.captureTaskMetadataArchive(
      includeValidatedOriginals: true,
      password: Self.testPassword,
      resolvedEntries: resolvedEntries,
      iterations: Self.testIterations
    )
    guard case .success = captureResult else {
      Issue.record("Expected capture success")
      return
    }
    let openResult = await state.openTaskMetadataArchiveOffline(password: Self.testPassword)
    guard case .success(let validation) = openResult else {
      Issue.record("Expected open success")
      return
    }

    // Separate plaintext warning check blocks recovery before touching disk.
    let unackedResult = await state.recoverTaskArchiveOriginals(
      from: validation,
      taskIDs: [fixture.infoHashV1],
      destinationDirectory: rootDir,
      acknowledgePlaintextCredentials: false
    )
    #expect(unackedResult == .failure(.plaintextWarningNotAcknowledged))

    // Watch-folder check blocks recovery into the configured watch folder and its subpaths.
    let watchResult = await state.recoverTaskArchiveOriginals(
      from: validation,
      taskIDs: [fixture.infoHashV1],
      destinationDirectory: watchChildDir,
      acknowledgePlaintextCredentials: true
    )
    if case .failure(.watchFolderRejected) = watchResult {
      // Expected.
    } else {
      Issue.record("Expected watchFolderRejected, got \(watchResult)")
    }
  }

  @Test("Archive cancellation state stops cleanup preview and removal")
  func archiveCancellationStopsCleanup() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue677-cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let fixture = Self.makeV1Torrent(name: "CancelCheck.tar", pieceSeed: 0xEF)
    state.torrents = [
      Self.makeTorrent(hash: fixture.infoHashV1, index: 3, name: "CancelCheck.tar")
    ]
    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)

    state.markTrackerCleanupArchiveCancelled()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.items.count == 1)
    #expect(preview.items[0].skipReason == .archiveCancelled)

    let removalResult = await state.executeTrackerCleanupTaskOnlyRemoval(preview: preview)
    #expect(removalResult.wasCancelledBeforeRemoval)
    #expect(removalResult.confirmedCount == 0)
    #expect(removalResult.outcomes.first?.skipReason == .archiveCancelled)
    #expect(state.torrents.count == 1)

    // Clearing the attached archive must preserve the active cancellation block.
    let clearedPreview = await state.applyTrackerCleanupArchiveValidation(
      nil,
      for: snapshot.groups[0]
    )
    #expect(state.fleetBridge.activeTrackerCleanupArchiveWasCancelled)
    #expect(clearedPreview.items.first?.skipReason == .archiveCancelled)
  }

  @Test("Multi-tier announce resolution and folder scan confirm matching originals")
  func multiTierAndFolderScanResolution() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue677-multitier")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let metadataDir = try Self.makeTempDir(prefix: "issue677-folder")
    defer { try? FileManager.default.removeItem(at: metadataDir) }

    let tier0 = ["https://t1.example.org/announce?passkey=AAA"]
    let tier1 = [
      "https://t2.example.org/announce?passkey=BBB",
      "https://t3.example.org/announce?passkey=CCC",
    ]
    let infoData = Self.bencodeDict([
      ("length", Self.bencodeInt(2_048)),
      ("name", Self.bencodeString("MultiTier.iso")),
      ("piece length", Self.bencodeInt(16_384)),
      ("pieces", Self.bencodeBytes(Data(repeating: 0x42, count: 20))),
      ("private", Self.bencodeInt(1)),
    ])
    let infoHash = Insecure.SHA1.hash(data: infoData)
      .map { String(format: "%02x", $0) }
      .joined()

    let encodeTier: ([String]) -> Data = { urls in
      var out = Data("l".utf8)
      for url in urls {
        out.append(Self.bencodeString(url))
      }
      out.append(UInt8(ascii: "e"))
      return out
    }
    var announceList = Data("l".utf8)
    announceList.append(encodeTier(tier0))
    announceList.append(encodeTier(tier1))
    announceList.append(UInt8(ascii: "e"))
    let torrentBytes = Self.bencodeDict([
      ("announce", Self.bencodeString(tier0[0])),
      ("announce-list", announceList),
      ("info", infoData),
    ])
    try torrentBytes.write(to: metadataDir.appendingPathComponent("multitier.torrent"))

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let torrent = Torrent(
      id: TorrentID(infoHash),
      transmissionID: 10,
      name: "MultiTier.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_048,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 2_048,
      downloadedEver: 2_048,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/data",
      addedDate: 1_700_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: tier0[0],
          host: "t1.example.org",
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 1_700_000_000,
          hasAnnounced: true
        ),
        TrackerStat(
          id: 1,
          announce: tier1[0],
          host: "t2.example.org",
          tier: 1,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 1_700_000_000,
          hasAnnounced: true
        ),
        TrackerStat(
          id: 2,
          announce: tier1[1],
          host: "t3.example.org",
          tier: 1,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "Success",
          lastAnnounceTime: 1_700_000_000,
          hasAnnounced: true
        ),
      ],
      isPrivate: true,
      secondsSeeding: 3_600
    )
    state.torrents = [torrent]

    let result = await state.resolveTaskMetadataOriginals(
      for: [torrent],
      metadataFolderURL: metadataDir
    )
    guard case .success(let entries) = result else {
      Issue.record("Expected folder-scan resolve success, got \(result)")
      return
    }
    #expect(entries.count == 1)
    #expect(entries[0].result.status == .validated)
    #expect(entries[0].result.confirmation == .independentlyConfirmed)
  }

  @Test("Capture rejects stale snapshot when connectionEpoch changes")
  func captureRejectsStaleSnapshot() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue677-stale")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let archiveDir = try Self.makeTempDir(prefix: "issue677-stale")
    defer { try? FileManager.default.removeItem(at: archiveDir) }

    let storage = TaskMetadataArchiveStorage(directoryURL: archiveDir)
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      taskArchiveStorage: storage
    )
    let fixture = Self.makeV1Torrent(name: "Stale.iso", pieceSeed: 0x77)
    state.torrents = [
      Self.makeTorrent(hash: fixture.infoHashV1, index: 4, name: "Stale.iso")
    ]
    let liveSnapshot = state.makeTaskMetadataCaptureSnapshot(scope: .server)
    let staleSnapshot = TaskMetadataCaptureSnapshot(
      expectedEpoch: liveSnapshot.expectedEpoch &+ 1,
      expectedProfileID: liveSnapshot.expectedProfileID,
      engineKind: liveSnapshot.engineKind,
      sourceVersion: liveSnapshot.sourceVersion,
      scope: liveSnapshot.scope,
      tasks: liveSnapshot.tasks,
      capturedAt: liveSnapshot.capturedAt
    )

    let captureResult = await state.captureTaskMetadataArchive(
      includeValidatedOriginals: false,
      password: Self.testPassword,
      iterations: Self.testIterations,
      snapshot: staleSnapshot
    )
    #expect(captureResult == .failure(.staleSource))
  }
}
