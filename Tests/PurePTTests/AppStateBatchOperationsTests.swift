import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class BatchOpsMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any], host: String)] = []
  private var torrentsArrayJSON: [[String: Any]]
  private var sessionRPCVersion: Int
  private var nextSetError: (any Error)?
  private var nextRemoveError: (any Error)?
  private var nextAddError: (any Error)?
  private var failSetOnIDs: Set<Int> = []

  init(torrentsJSON: String = "[]", rpcVersion: Int = 17) {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArrayJSON =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    self.sessionRPCVersion = rpcVersion
  }

  var calls: [(method: String, arguments: [String: Any], host: String)] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock { recordedCalls.removeAll() }
  }

  func setNextSetError(_ error: (any Error)?) {
    lock.withLock { nextSetError = error }
  }

  func setNextRemoveError(_ error: (any Error)?) {
    lock.withLock { nextRemoveError = error }
  }

  func setNextAddError(_ error: (any Error)?) {
    lock.withLock { nextAddError = error }
  }

  func setFailSetOnIDs(_ ids: Set<Int>) {
    lock.withLock { failSetOnIDs = ids }
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsArrayJSON =
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]
    let host = request.url?.host ?? ""

    let snapshot = lock.withLock {
      recordedCalls.append((method: method, arguments: arguments, host: host))
      let setErr = nextSetError
      if method == "torrent-set" || method == "torrent-set-location" {
        nextSetError = nil
      }
      let removeErr = nextRemoveError
      if method == "torrent-remove" {
        nextRemoveError = nil
      }
      let addErr = nextAddError
      if method == "torrent-add" {
        nextAddError = nil
      }
      return (torrentsArrayJSON, sessionRPCVersion, setErr, removeErr, addErr, failSetOnIDs)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "session-get":
      let json: [String: Any] = [
        "result": "success",
        "arguments": [
          "rpc-version": snapshot.1,
          "version": "4.0.5",
          "download-dir": "/downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
      return (try JSONSerialization.data(withJSONObject: json), response)

    case "torrent-get":
      let json: [String: Any] = [
        "result": "success",
        "arguments": ["torrents": snapshot.0],
      ]
      return (try JSONSerialization.data(withJSONObject: json), response)

    case "torrent-set", "torrent-set-location":
      if let err = snapshot.2 {
        throw err
      }
      if let ids = arguments["ids"] as? [Int],
        ids.contains(where: { snapshot.5.contains($0) })
      {
        let json: [String: Any] = ["result": "simulated rpc error"]
        return (try JSONSerialization.data(withJSONObject: json), response)
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)

    case "torrent-remove":
      if let err = snapshot.3 {
        throw err
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)

    case "torrent-add":
      if let err = snapshot.4 {
        throw err
      }
      let json: [String: Any] = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 99,
            "name": "Added.Torrent.Name",
            "hashString": String(repeating: "d", count: 40),
          ]
        ],
      ]
      return (try JSONSerialization.data(withJSONObject: json), response)

    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("AppState Batch Operation Outcomes & Label Undo")
@MainActor
struct AppStateBatchOperationsTests {
  private static let hashA = String(repeating: "a", count: 40)
  private static let hashB = String(repeating: "b", count: 40)

  private static func torrentJSON(id: Int, hash: String, name: String, labels: [String]) -> String {
    let labelsJSON = labels.map { "\"\($0)\"" }.joined(separator: ",")
    return """
      {
        "id": \(id),
        "hashString": "\(hash)",
        "name": "\(name)",
        "status": 6,
        "totalSize": 2048,
        "percentDone": 1.0,
        "sizeWhenDone": 2048,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.0,
        "uploadedEver": 2048,
        "downloadedEver": 2048,
        "eta": -1,
        "downloadDir": "/downloads",
        "error": 0,
        "errorString": "",
        "addedDate": 1700000000,
        "activityDate": 1700000100,
        "queuePosition": 0,
        "labels": [\(labelsJSON)],
        "trackerStats": []
      }
      """
  }

  @Test("Write-ahead logging failure stops unsent RPC calls completely")
  func writeAheadFailureStopsUnsentActions() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-wal-fail")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc"
    )
    let json = "[\(Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["old"]))]"
    let transport = BatchOpsMockTransport(torrentsJSON: json)
    let logStore = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: logStore
    )
    await appState.refresh(forceSessionFetch: true)
    transport.resetCalls()

    logStore.setFailAllWrites(true)
    await appState.setLabels(["new"], for: appState.torrents)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(appState.batchHistoryLastError != nil)
    #expect(logStore.loadAll().isEmpty)

    do {
      try await appState.moveTorrents(appState.torrents, to: "/mnt/target", move: true)
      Issue.record("Expected moveTorrents to throw when write-ahead intent fails")
    } catch {
      #expect(error is BatchOperationLogError)
    }
    #expect(transport.calls.filter { $0.method == "torrent-set-location" }.isEmpty)
  }

  @Test("Post-submit logging failure never repeats server RPC and marks outcome unknown")
  func postSubmitLoggingFailureNeverRepeatsRPC() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-post-log-fail")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc"
    )
    let json = "[\(Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: []))]"
    let transport = BatchOpsMockTransport(torrentsJSON: json)
    let wrapper = FailNthWriteStore(failOnWriteNumber: 2)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: wrapper
    )
    await appState.refresh(forceSessionFetch: true)
    transport.resetCalls()

    await appState.removeTorrents(appState.torrents, deleteLocalData: true)
    let removeCalls = transport.calls.filter { $0.method == "torrent-remove" }
    #expect(removeCalls.count == 1)
    let record = appState.batchOperationRecords.first
    #expect(record?.kind == .removal)
    #expect(record?.overallStatus == .unknown)
    #expect(record?.items.first?.failureCategory == .loggingFailed)
    #expect(record?.reversibility == .irreversibleDestructive)
  }

  @Test("Timeout on move records unknown and irreversible, never confirmed")
  func timeoutOnMoveRecordsUnknown() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-move-timeout")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc"
    )
    let json = "[\(Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: []))]"
    let transport = BatchOpsMockTransport(torrentsJSON: json)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)
    transport.setNextSetError(URLError(.timedOut))

    do {
      try await appState.moveTorrents(appState.torrents, to: "/mnt/secret-path", move: true)
      Issue.record("Expected timeout error")
    } catch {
      // Expected
    }
    let record = appState.batchOperationRecords.first
    #expect(record?.kind == .moveData)
    #expect(record?.overallStatus == .unknown)
    #expect(record?.items.first?.failureCategory == .timeout)
    #expect(record?.reversibility == .irreversibleUncertain)
  }

  @Test("Partial label batch success and P1 verified label undo flow")
  func partialSuccessAndLabelUndoFlow() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-label-undo")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc"
    )
    let initialJSON = """
      [
        \(Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha.Secret.Name", labels: ["movies"])),
        \(Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta.Secret.Name", labels: ["tv"]))
      ]
      """
    let transport = BatchOpsMockTransport(torrentsJSON: initialJSON)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)

    // Make torrent 2 fail so we get partial success (1 confirmed, 1 failed).
    transport.setFailSetOnIDs([2])
    await appState.addLabels(["pt"], to: appState.torrents)
    transport.setFailSetOnIDs([])

    guard let labelRecord = appState.batchOperationRecords.first else {
      Issue.record("Expected recorded label change")
      return
    }
    #expect(labelRecord.isPartialSuccess)
    #expect(labelRecord.statusCounts.confirmed == 1)
    #expect(labelRecord.statusCounts.failed == 1)

    // Update mock server state to reflect torrent 1 now having ["movies", "pt"].
    let afterA = Self.torrentJSON(
      id: 1,
      hash: Self.hashA,
      name: "Alpha.Secret.Name",
      labels: ["movies", "pt"]
    )
    let afterB = Self.torrentJSON(
      id: 2,
      hash: Self.hashB,
      name: "Beta.Secret.Name",
      labels: ["tv"]
    )
    let afterJSON = "[\(afterA),\(afterB)]"
    transport.setTorrentsJSON(afterJSON)
    await appState.refresh(forceSessionFetch: false)

    guard let preview = appState.prepareLabelUndoPreview(for: labelRecord.id) else {
      Issue.record("Expected undo preview")
      return
    }
    #expect(preview.eligibleItems.count == 1)
    #expect(preview.eligibleItems.first?.revertToLabels == ["movies"])
    #expect(preview.blockedItems.count == 1)

    // Live torrent display name resolves from live state, not from persisted history.
    if let itemA = labelRecord.items.first(where: { $0.torrentID == TorrentID(Self.hashA) }) {
      #expect(
        appState.resolveLiveTorrentDisplayName(for: itemA, serverID: profile.id)
          == "Alpha.Secret.Name"
      )
      #expect(appState.resolveLiveTorrentDisplayName(for: itemA, serverID: UUID()) == nil)
    }

    // Apply undo and verify original record item becomes undone and undo record is created.
    transport.resetCalls()
    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(didUndo)
    let setCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.arguments["labels"] as? [String] == ["movies"])

    let updatedOriginal = appState.batchOperationRecords.first { $0.id == labelRecord.id }
    #expect(
      updatedOriginal?.items.first { $0.torrentID == TorrentID(Self.hashA) }?.isUndone == true
    )
    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.undoneFromRecordID == labelRecord.id)
  }

  @Test("Relaunch converts pending requested operation to unknown and reconciles live state")
  func relaunchMarksPendingUnknownAndReconciles() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-relaunch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc"
    )
    let existingRecord = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .requested,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["old"], target: ["old", "new"])
        )
      ]
    )
    let store = InMemoryBatchOperationLogStore(records: [existingRecord])
    let json =
      "[\(Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["old", "new"]))]"
    let transport = BatchOpsMockTransport(torrentsJSON: json)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: store
    )

    // On init, leftover requested item was transitioned to unknown (interrupted).
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)
    #expect(appState.batchOperationRecords.first?.items.first?.failureCategory == .interrupted)
    #expect(appState.pendingBatchReconciliationCount == 1)

    await appState.refresh(forceSessionFetch: true)
    let changed = appState.reconcileAllPendingBatchRecords()
    #expect(changed == 1)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
    #expect(appState.pendingBatchReconciliationCount == 0)
  }

  @Test("Routed cross-server import records write-ahead intent bound to destination server")
  func routedImportRecordsAgainstDestinationServer() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-routed-import")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "127.0.0.2", port: 9091)
    let transport = BatchOpsMockTransport()
    let logStore = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: logStore
    )

    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      explicitServerID: serverB.id,
      explicitPaused: true
    )
    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready routing plan")
      return
    }
    let result = try await appState.addTorrentRouted(
      plan: plan,
      filenameOrMagnet: "magnet:?xt=urn:btih:\(Self.hashA)&dn=Secret",
      refreshAfterAdd: false
    )
    #expect(result.id == TorrentID(String(repeating: "d", count: 40)))
    let record = appState.batchOperationRecords.first
    #expect(record?.kind == .importTorrent)
    #expect(record?.serverID == serverB.id)
    #expect(record?.overallStatus == .confirmed)
    #expect(record?.items.first?.torrentID == result.id)
  }

  @Test("Reconcile requires full sync and keeps prior uncertain record on replaceRecord error")
  func reconcileRequiresFullSyncAndFailsClosedOnPersistError() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-reconcile-guards")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let pendingRecord = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .removal,
      items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
    )
    let store = FailNthWriteStore(failOnWriteNumber: 99)
    let transport = BatchOpsMockTransport(torrentsJSON: "[]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: store
    )
    try store.inner.recordIntent(pendingRecord, now: Date())
    appState.reloadBatchOperationHistory()

    // Before full torrent sync completes, absence from torrentsByID must NOT confirm removal.
    appState.connectionState = .connected
    appState.hasCompletedFullTorrentSync = false
    let prematureReport = appState.reconcileBatchRecord(pendingRecord.id)
    #expect(prematureReport?.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // After full sync, replaceRecord failure must keep the record unknown in memory.
    await appState.refresh(forceSessionFetch: true)
    store.inner.setFailAllWrites(true)
    let failedPersistReport = appState.reconcileBatchRecord(pendingRecord.id)
    #expect(failedPersistReport?.hasChanges == false)
    #expect(failedPersistReport?.canOfferRetry == false)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)
    #expect(appState.batchHistoryLastError != nil)
  }

  @Test("Corrupt batch history store surfaces loadError in AppState")
  func corruptStoreSurfacesLoadErrorInAppState() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-corrupt-load")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-appstate-corrupt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    try Data("{bad-json".utf8).write(to: fileURL)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let fileStore = FileBatchOperationLogStore(fileURL: fileURL)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: BatchOpsMockTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: fileStore
    )
    #expect(appState.batchHistoryLastError != nil)
  }

  @Test("Label undo blocks out-of-band edit after preview and handles partial failure")
  func labelUndoRevalidatesAndHandlesPartialFailure() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-edge")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let a = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["movies", "pt"])
    let b = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["tv", "pt"])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(a),\(b)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)

    let originalRecord = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: ["movies", "pt"])
        ),
        BatchOperationItem(
          torrentID: TorrentID(Self.hashB),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["tv"], target: ["tv", "pt"])
        ),
      ]
    )
    try appState.batchOperationLogStore.recordIntent(originalRecord, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
      Issue.record("Expected preview")
      return
    }
    #expect(preview.eligibleItems.count == 2)

    // Partial failure on torrent 2 must return false and mark only torrent 1 undone.
    transport.setFailSetOnIDs([2])
    let partialResult = await appState.applyLabelUndo(preview: preview)
    transport.setFailSetOnIDs([])
    #expect(!partialResult)
    let afterPartial = appState.batchOperationRecords.first { $0.id == originalRecord.id }
    #expect(afterPartial?.items[0].isUndone == true)
    #expect(afterPartial?.items[1].isUndone == false)

    // Simulate out-of-band edit on torrent 2 after preview — applyLabelUndo must refuse!
    let editedB = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["external"])
    transport.setTorrentsJSON("[\(a),\(editedB)]")
    await appState.refresh(forceSessionFetch: false)
    transport.resetCalls()
    let staleResult = await appState.applyLabelUndo(preview: preview)
    #expect(!staleResult)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
  }

  @Test("Tracker edits and batch tracker replacement record redacted outcomes")
  func trackerEditsRecordRedactedOutcomes() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-tracker-edits")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let passkey = "pk11223344556677889900aabbccddeeff"
    let oldURL = "https://old.tracker.example/announce?passkey=\(passkey)"
    let newURL = "https://new.tracker.example/announce?passkey=\(passkey)"
    let torrentWithTracker = """
      {
        "id": 1,
        "hashString": "\(Self.hashA)",
        "name": "Alpha.Secret",
        "status": 6,
        "totalSize": 2048,
        "percentDone": 1.0,
        "sizeWhenDone": 2048,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 1.0,
        "uploadedEver": 2048,
        "downloadedEver": 2048,
        "eta": -1,
        "downloadDir": "/downloads",
        "error": 0,
        "errorString": "",
        "addedDate": 1700000000,
        "activityDate": 1700000100,
        "queuePosition": 0,
        "labels": [],
        "trackerStats": [
          {
            "id": 0,
            "tier": 0,
            "announce": "\(oldURL)",
            "host": "old.tracker.example",
            "lastAnnounceResult": "Success",
            "lastAnnounceSucceeded": true,
            "lastAnnounceTime": 1700000000,
            "seederCount": 10,
            "leecherCount": 1
          }
        ]
      }
      """
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentWithTracker)]")
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-tracker-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("batch-operation-log-v1.json")
    let fileStore = FileBatchOperationLogStore(fileURL: fileURL)

    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: fileStore
    )
    await appState.refresh(forceSessionFetch: true)

    // Timeout on addTracker must record unknown, never confirmed.
    transport.setNextSetError(URLError(.timedOut))
    do {
      try await appState.addTracker(announce: newURL, to: appState.torrents[0])
      Issue.record("Expected timeout")
    } catch {
      // Expected
    }
    let addRecord = appState.batchOperationRecords.first
    #expect(addRecord?.kind == .trackerEdit)
    #expect(addRecord?.overallStatus == .unknown)
    #expect(addRecord?.items.first?.failureCategory == .timeout)

    // Batch tracker replacement records confirmed outcome without raw URL/passkey leakage.
    let preview = BatchTrackerReplacePlanner.preview(
      torrents: appState.torrents,
      find: "old.tracker.example",
      replace: "new.tracker.example",
      caseInsensitive: false
    )
    let outcome = await appState.applyBatchTrackerReplacement(preview)
    #expect(outcome.updatedTorrentCount == 1)
    let batchRecord = appState.batchOperationRecords.first
    #expect(batchRecord?.kind == .trackerEdit)
    #expect(batchRecord?.overallStatus == .confirmed)

    let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(!rawJSON.contains(passkey))
    #expect(!rawJSON.contains(oldURL))
    #expect(!rawJSON.contains(newURL))
    #expect(!rawJSON.contains("Alpha.Secret"))
  }
}

private final class FailNthWriteStore: BatchOperationLogStoring, @unchecked Sendable {
  let inner = InMemoryBatchOperationLogStore()
  private let lock = NSLock()
  private var writeCount = 0
  private let failOnWriteNumber: Int

  init(failOnWriteNumber: Int) {
    self.failOnWriteNumber = failOnWriteNumber
  }

  private func bumpAndCheck() throws {
    let shouldFail = lock.withLock { () -> Bool in
      writeCount += 1
      return writeCount == failOnWriteNumber
    }
    if shouldFail {
      throw BatchOperationLogError.writeFailed("Simulated post-submit write failure")
    }
  }

  func loadAll() -> [BatchOperationRecord] { inner.loadAll() }
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy { inner.loadRetentionPolicy() }
  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try bumpAndCheck()
    try inner.updateRetentionPolicy(policy, now: now)
  }
  func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    try bumpAndCheck()
    try inner.recordIntent(record, now: now)
  }
  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    try bumpAndCheck()
    try inner.updateItemStatuses(recordID: recordID, updates: updates, now: now)
  }
  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try bumpAndCheck()
    try inner.replaceRecord(record, now: now)
  }
  func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try inner.markRestartPendingAsUnknown(now: now)
  }
  func clearAll() throws { try inner.clearAll() }
  func clear(olderThan cutoff: Date) throws { try inner.clear(olderThan: cutoff) }
  func pruneExpired(now: Date) throws { try inner.pruneExpired(now: now) }
}
