import Foundation
import Testing

@testable import PurePTCore

@Suite("Batch Operation Models, Redaction, Store & Reconciler")
struct BatchOperationModelsAndStoreTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)
  private static let hashC = String(repeating: "c", count: 40)

  private static func makeProfile(
    id: UUID = UUID(),
    name: String = "Primary",
    host: String = "127.0.0.1",
    port: Int = 9091,
    username: String = "admin",
    password: String = "super-secret-password",
    engine: EngineKind = .transmission
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      rpcPath: engine.defaultRPCPath,
      useHTTPS: false,
      username: username,
      password: password,
      engine: engine
    )
  }

  private static func makeTorrent(
    hash: String,
    name: String = "Sensitive.Release.Name.mkv",
    labels: [String] = []
  ) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_024,
      downloadedEver: 1_024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/mnt/secret-nas/movies/private",
      addedDate: 1_700_000_000,
      trackerStats: [],
      labels: labels
    )
  }

  @Test("Timeout and network errors classify as uncertain and never confirmed")
  func timeoutClassificationIsNeverSuccess() {
    let urlTimeout = URLError(.timedOut)
    let category1 = BatchFailureCategory.classify(error: urlTimeout)
    #expect(category1 == .timeout)
    #expect(category1.isUncertainAfterDispatch)

    let rpcTimeout = TransmissionRPCError.networkError("The request timed out.")
    let category2 = BatchFailureCategory.classify(error: rpcTimeout)
    #expect(category2 == .timeout)
    #expect(category2.isUncertainAfterDispatch)

    let httpTimeout = TransmissionRPCError.httpError(statusCode: 504, message: nil)
    let category3 = BatchFailureCategory.classify(error: httpTimeout)
    #expect(category3 == .timeout)
    #expect(category3.isUncertainAfterDispatch)

    let rejected = TransmissionRPCError.rpcError(result: "duplicate torrent")
    let category4 = BatchFailureCategory.classify(error: rejected)
    #expect(category4 == .rpcRejected)
    #expect(!category4.isUncertainAfterDispatch)
  }

  @Test("Persisted JSON strictly excludes dummy passkeys, paths, URLs, tokens, and names")
  func persistedJSONExcludesSecretsPathsURLsAndNames() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-batch-log-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let dummyPasskey = "pk99887766554433221100aabbccddeeff"
    let dummyRemotePath = "/mnt/secret-nas/private/releases/SecretMovie"
    let dummyTrackerURL = "https://tracker.secret.example/announce?passkey=\(dummyPasskey)"
    let dummyPassword = "ultra-secret-rpc-password-999"
    let dummyToken = "SID=deadbeefcafebabe1234567890"
    let dummyTorrentName = "TopSecret.Internal.2026.2160p.REMUX"

    let profile = Self.makeProfile(
      name: "Seedbox-\(dummyPasskey)",
      host: "secret-box.example.com",
      username: "secret-user",
      password: dummyPassword
    )
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    // Attempt unsafe label delta containing secrets/paths/URLs — must return nil!
    #expect(BatchLabelDelta.makeSafe(prior: [], target: [dummyRemotePath]) == nil)
    #expect(BatchLabelDelta.makeSafe(prior: [], target: [dummyTrackerURL]) == nil)
    #expect(BatchLabelDelta.makeSafe(prior: [], target: ["passkey=\(dummyPasskey)"]) == nil)
    #expect(BatchLabelDelta.makeSafe(prior: [], target: [dummyToken]) == nil)
    #expect(BatchLabelDelta.makeSafe(prior: [], target: [dummyPasskey]) == nil)
    #expect(BatchLabelDelta.makeSafe(prior: ["movies"], target: ["movies", "pt"]) != nil)

    let moveItem = BatchOperationItem(
      torrentID: TorrentID(Self.hashA),
      status: .unknown,
      failureCategory: .timeout,
      evidenceDigest: BatchOperationDigest.forMove(location: dummyRemotePath, moveFiles: true)
    )
    let trackerItem = BatchOperationItem(
      torrentID: TorrentID(Self.hashB),
      status: .failed,
      failureCategory: .rpcRejected,
      evidenceDigest: BatchOperationDigest.forTrackerChange(
        action: "replace",
        urls: [dummyTrackerURL]
      )
    )
    let removalItem = BatchOperationItem(
      torrentID: TorrentID(Self.hashC),
      status: .confirmed,
      wasLocalDataDeletionRequested: true
    )
    // Passing an arbitrary torrent name into TorrentID must be rejected by the allowlist.
    let badIDItem = BatchOperationItem(
      torrentID: TorrentID(dummyTorrentName),
      status: .requested
    )

    let now = Date(timeIntervalSince1970: 1_750_000_000)
    try store.recordIntent(
      BatchOperationRecord(
        createdAt: now,
        serverID: profile.id,
        serverEngine: profile.engine,
        serverConnectionToken: profile.fleetConnectionToken,
        kind: .moveData,
        items: [moveItem]
      ),
      now: now
    )
    try store.recordIntent(
      BatchOperationRecord(
        createdAt: now,
        serverID: profile.id,
        serverEngine: profile.engine,
        serverConnectionToken: profile.fleetConnectionToken,
        kind: .trackerEdit,
        items: [trackerItem]
      ),
      now: now
    )
    try store.recordIntent(
      BatchOperationRecord(
        createdAt: now,
        serverID: profile.id,
        serverEngine: profile.engine,
        serverConnectionToken: profile.fleetConnectionToken,
        kind: .removal,
        items: [removalItem, badIDItem]
      ),
      now: now
    )

    let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(!rawJSON.contains(dummyPasskey))
    #expect(!rawJSON.contains(dummyRemotePath))
    #expect(!rawJSON.contains(dummyTrackerURL))
    #expect(!rawJSON.contains(dummyPassword))
    #expect(!rawJSON.contains(dummyToken))
    #expect(!rawJSON.contains(dummyTorrentName))
    #expect(!rawJSON.contains("secret-box.example.com"))
    #expect(!rawJSON.contains("secret-user"))
    #expect(!rawJSON.contains("Seedbox-"))

    // Verify destructive and uncertain operations report irreversible reversibility.
    let loaded = store.loadAll()
    let moveRecord = loaded.first { $0.kind == .moveData }
    let removalRecord = loaded.first { $0.kind == .removal }
    #expect(moveRecord?.reversibility == .irreversibleUncertain)
    #expect(removalRecord?.reversibility == .irreversibleDestructive)
    #expect(removalRecord?.requestedLocalDataDeletion == true)
  }

  @Test("Retention expiry, max record cap, clearing, and relaunch pending transition")
  func retentionExpiryClearingAndRestartTransition() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-batch-retention-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")

    let profile = Self.makeProfile()
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
    let store = FileBatchOperationLogStore(fileURL: fileURL)

    // Write an expired record (40 days old) and a pending record (1 day old).
    let oldRecord = BatchOperationRecord(
      createdAt: baseTime.addingTimeInterval(-40 * 86_400),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: [], target: ["old"])
        )
      ]
    )
    let pendingRecord = BatchOperationRecord(
      createdAt: baseTime.addingTimeInterval(-86_400),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashB),
          status: .requested,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["a"], target: ["a", "b"])
        )
      ]
    )
    try store.recordIntent(oldRecord, now: baseTime)
    try store.recordIntent(pendingRecord, now: baseTime)

    // Expired record pruned automatically under default 30-day retention.
    #expect(store.loadAll().count == 1)
    #expect(store.loadAll().first?.id == pendingRecord.id)

    // Simulate relaunch with a fresh store instance reading the same file.
    let relaunchedStore = FileBatchOperationLogStore(fileURL: fileURL)
    let transitioned = try relaunchedStore.markRestartPendingAsUnknown(now: baseTime)
    #expect(transitioned == 1)
    let afterRestart = relaunchedStore.loadAll().first
    #expect(afterRestart?.overallStatus == .unknown)
    #expect(afterRestart?.items.first?.failureCategory == .interrupted)
    #expect(afterRestart?.reversibility == .irreversibleUncertain)

    // Enforce maxRecords cap.
    try relaunchedStore.updateRetentionPolicy(
      BatchHistoryRetentionPolicy(maxRecords: 10, maxAgeDays: 30),
      now: baseTime
    )
    for i in 0..<15 {
      try relaunchedStore.recordIntent(
        BatchOperationRecord(
          createdAt: baseTime.addingTimeInterval(Double(i)),
          serverID: profile.id,
          serverEngine: profile.engine,
          serverConnectionToken: profile.fleetConnectionToken,
          kind: .moveData,
          items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .confirmed)]
        ),
        now: baseTime.addingTimeInterval(Double(i))
      )
    }
    #expect(relaunchedStore.loadAll().count == 10)

    // Clear all removes every record.
    try relaunchedStore.clearAll()
    #expect(relaunchedStore.loadAll().isEmpty)
  }

  @Test("Reconciler verifies live labels, detects out-of-band edits, and blocks repointed profile")
  func reconcilerAndRetryGating() {
    let profile = Self.makeProfile()
    let repointedProfile = Self.makeProfile(id: profile.id, host: "10.0.0.99", port: 9091)
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let itemApplied = BatchOperationItem(
      torrentID: TorrentID(Self.hashA),
      status: .unknown,
      failureCategory: .timeout,
      labelDelta: BatchLabelDelta.makeSafe(prior: ["old"], target: ["new"])
    )
    let itemNotApplied = BatchOperationItem(
      torrentID: TorrentID(Self.hashB),
      status: .unknown,
      failureCategory: .timeout,
      labelDelta: BatchLabelDelta.makeSafe(prior: ["keep"], target: ["keep", "added"])
    )
    let itemDiverged = BatchOperationItem(
      torrentID: TorrentID(Self.hashC),
      status: .unknown,
      failureCategory: .timeout,
      labelDelta: BatchLabelDelta.makeSafe(prior: ["x"], target: ["y"])
    )

    let record = BatchOperationRecord(
      createdAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [itemApplied, itemNotApplied, itemDiverged]
    )

    // Before reconciliation, retry must be blocked.
    #expect(
      BatchOperationReconciler.retryEligibility(for: record, liveProfile: profile)
        == .blockedReconciliationRequired
    )

    let liveTorrents: [TorrentID: Torrent] = [
      TorrentID(Self.hashA): Self.makeTorrent(hash: Self.hashA, labels: ["new"]),
      TorrentID(Self.hashB): Self.makeTorrent(hash: Self.hashB, labels: ["keep"]),
      TorrentID(Self.hashC): Self.makeTorrent(hash: Self.hashC, labels: ["external-edit"]),
    ]

    // Repointed profile must block reconciliation and retry!
    let repointedReport = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: repointedProfile,
      liveTorrentsByID: liveTorrents,
      now: now
    )
    #expect(!repointedReport.canOfferRetry)
    #expect(repointedReport.itemResults.allSatisfy { $0.outcome == .serverChanged })
    #expect(
      BatchOperationReconciler.retryEligibility(for: record, liveProfile: repointedProfile)
        == .blockedServerChanged
    )

    // Matching profile reconciles each item accurately.
    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: profile,
      liveTorrentsByID: liveTorrents,
      now: now
    )
    #expect(report.hasChanges)
    #expect(report.updatedRecord.items[0].status == .confirmed)
    #expect(report.updatedRecord.items[1].status == .failed)
    #expect(report.updatedRecord.items[2].status == .unknown)
    #expect(report.updatedRecord.isPartialSuccess)
    // Because itemDiverged is still unknown, retry remains blocked until resolved.
    #expect(!report.canOfferRetry)

    // Move edits stay manual-verification unknown because paths are not stored.
    let moveRecord = BatchOperationRecord(
      createdAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .moveData,
      items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
    )
    let moveReport = BatchOperationReconciler.reconcile(
      record: moveRecord,
      liveProfile: profile,
      liveTorrentsByID: liveTorrents,
      now: now
    )
    #expect(moveReport.itemResults.first?.outcome == .requiresManualVerification)
    #expect(moveReport.updatedRecord.items.first?.status == .unknown)
  }

  @Test("P1 label undo preview enforces matching state, server binding, and canonical identity")
  func labelUndoEligibilityChecks() {
    let profile = Self.makeProfile()
    let repointed = Self.makeProfile(id: profile.id, password: "changed-password")
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let eligibleItem = BatchOperationItem(
      torrentID: TorrentID(Self.hashA),
      status: .confirmed,
      labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: ["movies", "pt"])
    )
    let fallbackItem = BatchOperationItem(
      torrentID: TorrentID.fallback(transmissionID: 42),
      status: .confirmed,
      labelDelta: BatchLabelDelta.makeSafe(prior: [], target: ["pt"])
    )
    let record = BatchOperationRecord(
      createdAt: now,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [eligibleItem, fallbackItem]
    )

    let matchingTorrents: [TorrentID: Torrent] = [
      TorrentID(Self.hashA): Self.makeTorrent(hash: Self.hashA, labels: ["movies", "pt"])
    ]
    let preview = BatchOperationReconciler.buildLabelUndoPreview(
      for: record,
      liveProfile: profile,
      liveTorrentsByID: matchingTorrents
    )
    #expect(preview.eligibleItems.count == 1)
    #expect(preview.eligibleItems.first?.revertToLabels == ["movies"])
    #expect(preview.blockedItems.count == 1)
    #expect(preview.blockedItems.first?.blockReason == .nonCanonicalTorrentIdentity)

    // Out-of-band edit blocks undo.
    let editedTorrents: [TorrentID: Torrent] = [
      TorrentID(Self.hashA): Self.makeTorrent(hash: Self.hashA, labels: ["movies", "other"])
    ]
    let divergedPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: record,
      liveProfile: profile,
      liveTorrentsByID: editedTorrents
    )
    #expect(divergedPreview.eligibleItems.isEmpty)
    if case .stateDiverged? = divergedPreview.items.first?.blockReason {
      // Expected
    } else {
      Issue.record("Expected stateDiverged block reason")
    }

    // Repointed profile / changed password blocks undo.
    let repointedPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: record,
      liveProfile: repointed,
      liveTorrentsByID: matchingTorrents
    )
    #expect(repointedPreview.items.first?.blockReason == .serverIdentityChanged)
  }

  @Test("Magnet infohash extraction works without storing raw URI")
  func magnetInfoHashExtraction() {
    let magnet =
      "magnet:?xt=urn:btih:\(Self.hashA.uppercased())&dn=SecretName&tr=https://t.example/passkey123"
    #expect(BatchOperationSanitizer.extractInfoHash(fromMagnet: magnet) == TorrentID(Self.hashA))
    #expect(
      BatchOperationSanitizer.extractInfoHash(fromMagnet: "https://example.com/a.torrent") == nil)
  }

  @Test("addedTorrentFileSelectionFailed classifies as uncertain, not retryable failed")
  func addedTorrentFileSelectionFailedIsUncertain() {
    let err = TransmissionRPCError.addedTorrentFileSelectionFailed(
      name: "SomeTorrent",
      detail: "file selection rpc error"
    )
    let category = BatchFailureCategory.classify(error: err)
    #expect(category == .unknown)
    #expect(category.isUncertainAfterDispatch)
  }

  @Test("isSafeLabel rejects non-hex, short-hex, prefixed tokens, and percent-encoded delimiters")
  func safeLabelTightenedChecks() {
    #expect(!BatchOperationSanitizer.isSafeLabel("deadbeef01234567"))
    #expect(!BatchOperationSanitizer.isSafeLabel("r4nd0mp4ssk3yw1thl3tt3rs12345678"))
    #expect(!BatchOperationSanitizer.isSafeLabel("pk_a1b2c3d4e5f6g7h8i9j0"))
    #expect(!BatchOperationSanitizer.isSafeLabel("token_abc123def456"))
    #expect(!BatchOperationSanitizer.isSafeLabel("auth_xyz987654321"))
    #expect(!BatchOperationSanitizer.isSafeLabel("sid_1234567890abcdef"))
    #expect(!BatchOperationSanitizer.isSafeLabel("ghp_1234567890abcdef1234"))
    #expect(!BatchOperationSanitizer.isSafeLabel("movies%2fprivate"))
    #expect(!BatchOperationSanitizer.isSafeLabel("key%3dvalue"))
    #expect(!BatchOperationSanitizer.isSafeLabel("http%3afoo"))
    #expect(!BatchOperationSanitizer.isSafeLabel("nas%5cshare"))

    #expect(BatchOperationSanitizer.isSafeLabel("Movies"))
    #expect(BatchOperationSanitizer.isSafeLabel("4K"))
    #expect(BatchOperationSanitizer.isSafeLabel("Cross-Seed"))
    #expect(BatchOperationSanitizer.isSafeLabel("TV-Shows"))
    #expect(BatchOperationSanitizer.isSafeLabel("hd-remux"))
  }

  @Test("BatchOperationRecord decode rejects non-SHA-256 serverConnectionToken")
  func recordDecodeRejectsTamperedServerToken() {
    let rawJSON = """
      {
        "id": "\(UUID().uuidString)",
        "createdAt": "2026-01-01T00:00:00Z",
        "updatedAt": "2026-01-01T00:00:00Z",
        "serverID": "\(UUID().uuidString)",
        "serverEngine": "transmission",
        "serverConnectionToken": "https://user:secret@example.com/transmission/rpc",
        "kind": "label_change",
        "isDestructive": false,
        "items": []
      }
      """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    #expect(throws: DecodingError.self) {
      _ = try decoder.decode(BatchOperationRecord.self, from: Data(rawJSON.utf8))
    }
  }

  @Test("Corrupt archive and newer schemaVersion fail closed, preserve file, and write 0600")
  func corruptArchiveAndNewerSchemaFailClosed() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-batch-corrupt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let corruptPayload = "{not valid json"
    try Data(corruptPayload.utf8).write(to: fileURL)

    let corruptStore = FileBatchOperationLogStore(fileURL: fileURL)
    #expect(corruptStore.loadError != nil)
    let profile = Self.makeProfile()
    let sampleRecord = BatchOperationRecord(
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .requested)]
    )

    #expect(throws: BatchOperationLogError.self) {
      try corruptStore.recordIntent(sampleRecord, now: Date())
    }
    #expect(try String(contentsOf: fileURL, encoding: .utf8) == corruptPayload)

    let futureFileURL = tempDir.appendingPathComponent("future-log.json")
    let futureJSON = #"{"schemaVersion":99,"records":[]}"#
    try Data(futureJSON.utf8).write(to: futureFileURL)
    let futureStore = FileBatchOperationLogStore(fileURL: futureFileURL)
    #expect(futureStore.loadError != nil)
    #expect(throws: BatchOperationLogError.self) {
      try futureStore.recordIntent(sampleRecord, now: Date())
    }
    #expect(try String(contentsOf: futureFileURL, encoding: .utf8) == futureJSON)

    try corruptStore.clearAll()
    #expect(corruptStore.loadError == nil)
    let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(files.contains { $0.hasPrefix("batch-operation-log-corrupt-") })

    #if canImport(Darwin)
      let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
      let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
      #expect(perms == 0o600)
    #endif
  }

  @Test("Reconcile requires inventoryCapturedAt strictly newer than operation items")
  func reconcileRequiresPostOperationInventoryTimestamp() {
    let profile = Self.makeProfile()
    let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
    let opTime = baseTime.addingTimeInterval(10)
    let laterItemTime = baseTime.addingTimeInterval(20)
    let midSyncTime = baseTime.addingTimeInterval(15)
    let freshSyncTime = baseTime.addingTimeInterval(25)

    let removalRecord = BatchOperationRecord(
      createdAt: opTime,
      updatedAt: opTime,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .removal,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .unknown,
          failureCategory: nil,
          updatedAt: opTime
        )
      ]
    )
    let staleTorrents: [TorrentID: Torrent] = [
      TorrentID(Self.hashA): Self.makeTorrent(hash: Self.hashA, labels: [])
    ]

    // Strictly older snapshot must leave removal unknown without mutating metadata.
    let staleReport = BatchOperationReconciler.reconcile(
      record: removalRecord,
      liveProfile: profile,
      liveTorrentsByID: staleTorrents,
      inventoryCapturedAt: baseTime,
      now: freshSyncTime
    )
    #expect(!staleReport.hasChanges)
    #expect(!staleReport.canOfferRetry)
    #expect(staleReport.itemResults.first?.outcome == .unavailable)
    #expect(staleReport.updatedRecord.items.first?.status == .unknown)
    #expect(staleReport.updatedRecord.items.first?.failureCategory == nil)
    #expect(staleReport.updatedRecord.items.first?.reconciledAt == nil)
    #expect(staleReport.updatedRecord.items.first?.updatedAt == opTime)

    // Equal-timestamp snapshot also fails closed.
    let equalReport = BatchOperationReconciler.reconcile(
      record: removalRecord,
      liveProfile: profile,
      liveTorrentsByID: staleTorrents,
      inventoryCapturedAt: opTime,
      now: freshSyncTime
    )
    #expect(!equalReport.hasChanges)
    #expect(equalReport.itemResults.first?.outcome == .unavailable)
    #expect(equalReport.updatedRecord.items.first?.status == .unknown)

    // Strictly newer snapshot without the torrent confirms removal.
    let confirmedRemoval = BatchOperationReconciler.reconcile(
      record: removalRecord,
      liveProfile: profile,
      liveTorrentsByID: [:],
      inventoryCapturedAt: freshSyncTime,
      now: freshSyncTime
    )
    #expect(confirmedRemoval.hasChanges)
    #expect(confirmedRemoval.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(confirmedRemoval.updatedRecord.items.first?.status == .confirmed)

    // Lost add reply with known hash must not fail against an older empty cache.
    let importRecord = BatchOperationRecord(
      createdAt: opTime,
      updatedAt: opTime,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .importTorrent,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: opTime
        )
      ]
    )
    let staleImport = BatchOperationReconciler.reconcile(
      record: importRecord,
      liveProfile: profile,
      liveTorrentsByID: [:],
      inventoryCapturedAt: baseTime,
      now: freshSyncTime
    )
    #expect(!staleImport.hasChanges)
    #expect(staleImport.itemResults.first?.outcome == .unavailable)
    #expect(staleImport.updatedRecord.items.first?.status == .unknown)

    let confirmedImport = BatchOperationReconciler.reconcile(
      record: importRecord,
      liveProfile: profile,
      liveTorrentsByID: staleTorrents,
      inventoryCapturedAt: freshSyncTime,
      now: freshSyncTime
    )
    #expect(confirmedImport.hasChanges)
    #expect(confirmedImport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(confirmedImport.updatedRecord.items.first?.status == .confirmed)

    // Per-item timestamp check: midSyncTime covers item1 (opTime) but not item2 (laterItemTime).
    let mixedRecord = BatchOperationRecord(
      createdAt: opTime,
      updatedAt: laterItemTime,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .removal,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: opTime
        ),
        BatchOperationItem(
          torrentID: TorrentID(Self.hashB),
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: laterItemTime
        ),
      ]
    )
    let mixedReport = BatchOperationReconciler.reconcile(
      record: mixedRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashB): Self.makeTorrent(hash: Self.hashB, labels: [])],
      inventoryCapturedAt: midSyncTime,
      now: freshSyncTime
    )
    #expect(mixedReport.hasChanges)
    #expect(!mixedReport.canOfferRetry)
    #expect(mixedReport.updatedRecord.items[0].status == .confirmed)
    #expect(mixedReport.updatedRecord.items[1].status == .unknown)
    #expect(mixedReport.itemResults[1].outcome == .unavailable)
    #expect(mixedReport.updatedRecord.items[1].reconciledAt == nil)
    #expect(mixedReport.updatedRecord.items[1].updatedAt == laterItemTime)

    // Requested item with nil failureCategory must remain completely untouched when live inventory
    // is nil or stale.
    let requestedRecord = BatchOperationRecord(
      createdAt: opTime,
      updatedAt: opTime,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .removal,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .requested,
          failureCategory: nil,
          updatedAt: opTime
        )
      ]
    )
    let nilInventoryReport = BatchOperationReconciler.reconcile(
      record: requestedRecord,
      liveProfile: profile,
      liveTorrentsByID: nil,
      inventoryCapturedAt: nil,
      now: freshSyncTime
    )
    #expect(!nilInventoryReport.hasChanges)
    #expect(nilInventoryReport.itemResults.first?.outcome == .unavailable)
    #expect(nilInventoryReport.updatedRecord.items.first?.status == .requested)
    #expect(nilInventoryReport.updatedRecord.items.first?.failureCategory == nil)
    #expect(nilInventoryReport.updatedRecord.items.first?.reconciledAt == nil)
    #expect(nilInventoryReport.updatedRecord.items.first?.updatedAt == opTime)

    let staleRequestedReport = BatchOperationReconciler.reconcile(
      record: requestedRecord,
      liveProfile: profile,
      liveTorrentsByID: staleTorrents,
      inventoryCapturedAt: baseTime,
      now: freshSyncTime
    )
    #expect(!staleRequestedReport.hasChanges)
    #expect(staleRequestedReport.itemResults.first?.outcome == .unavailable)
    #expect(staleRequestedReport.updatedRecord.items.first?.status == .requested)
    #expect(staleRequestedReport.updatedRecord.items.first?.failureCategory == nil)
    #expect(staleRequestedReport.updatedRecord.items.first?.reconciledAt == nil)
    #expect(staleRequestedReport.updatedRecord.items.first?.updatedAt == opTime)
  }
}
