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
  private var nextGetError: (any Error)?
  private var nextRemoveError: (any Error)?
  private var nextAddError: (any Error)?
  private var failSetOnIDs: Set<Int> = []
  private var onSetLabels: (@Sendable ([Int], [String]) -> Void)?
  private var onGetTorrents: (@Sendable () async -> Void)?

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

  func setNextGetError(_ error: (any Error)?) {
    lock.withLock { nextGetError = error }
  }

  func setOnGetTorrents(_ hook: @escaping @MainActor @Sendable () -> Void) {
    lock.withLock { onGetTorrents = { await hook() } }
  }

  func setOnSetLabels(_ hook: (@Sendable ([Int], [String]) -> Void)?) {
    lock.withLock { onSetLabels = hook }
  }

  func setOnGetTorrents(_ hook: (@Sendable () async -> Void)?) {
    lock.withLock { onGetTorrents = hook }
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
      let getErr = nextGetError
      if method == "torrent-get" {
        nextGetError = nil
      }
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
      return (
        torrentsArrayJSON, sessionRPCVersion, setErr, removeErr, addErr, failSetOnIDs, getErr,
        onSetLabels, onGetTorrents
      )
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
      if let hook = snapshot.8 {
        await hook()
      }
      if let err = snapshot.6 {
        throw err
      }
      let filteredTorrents: [[String: Any]]
      if let rawIDs = arguments["ids"] as? [Any] {
        var requestedNumeric = Set<Int>()
        var requestedHashes = Set<String>()
        for entry in rawIDs {
          if let num = entry as? Int {
            requestedNumeric.insert(num)
          } else if let str = entry as? String {
            requestedHashes.insert(str.lowercased())
          }
        }
        filteredTorrents = snapshot.0.filter { item in
          let matchesID = (item["id"] as? Int).map { requestedNumeric.contains($0) } ?? false
          let matchesHash =
            (item["hashString"] as? String).map { requestedHashes.contains($0.lowercased()) }
            ?? false
          return matchesID || matchesHash
        }
      } else {
        filteredTorrents = snapshot.0
      }
      let json: [String: Any] = [
        "result": "success",
        "arguments": ["torrents": filteredTorrents],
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
      if method == "torrent-set",
        let hook = snapshot.7,
        let ids = arguments["ids"] as? [Int],
        let labels = arguments["labels"] as? [String]
      {
        hook(ids, labels)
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

  @Test("Dropped removal with stale cache stays unknown until fresh inventory confirms it")
  func droppedRemovalWithStaleCacheStaysUnknownUntilFreshSync() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-removal-stale-cache")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let clock = MutableTestClock(baseTime: 1_750_000_000)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    // Initial full sync captures Alpha at t=0.
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.torrentsByID[TorrentID(Self.hashA)] != nil)

    // Daemon removes Alpha at t=10, but the reply is lost.
    clock.advanceTo(offset: 10)
    transport.setTorrentsJSON("[]")
    transport.setNextRemoveError(URLError(.timedOut))
    await appState.removeTorrents([appState.torrents[0]], deleteLocalData: false)

    let record = try #require(appState.batchOperationRecords.first)
    #expect(record.kind == .removal)
    #expect(record.overallStatus == .unknown)
    #expect(record.items.first?.failureCategory == .timeout)

    // Premature reconcile at t=20 must reject the stale t=0 cache and keep status unknown.
    clock.advanceTo(offset: 20)
    let staleReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(!staleReport.hasChanges)
    #expect(!staleReport.canOfferRetry)
    #expect(staleReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)
    #expect(appState.batchOperationRecords.first?.items.first?.reconciledAt == nil)
    #expect(
      appState.batchOperationRecords.first?.items.first?.updatedAt
        == Date(timeIntervalSince1970: 1_750_000_010)
    )

    // Fresh sync at t=30 without Alpha allows reconciliation at t=40 to confirm removal.
    clock.advanceTo(offset: 30)
    await appState.refresh(forceSessionFetch: false)
    clock.advanceTo(offset: 40)
    let freshReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(freshReport.hasChanges)
    #expect(freshReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
    #expect(appState.pendingBatchReconciliationCount == 0)
  }

  @Test("Dropped import with known hash and stale cache stays unknown until fresh sync")
  func droppedImportWithKnownHashAndStaleCacheStaysUnknownUntilFreshSync() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-import-stale-cache")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let clock = MutableTestClock(baseTime: 1_750_000_000)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = BatchOpsMockTransport(torrentsJSON: "[]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await appState.refresh(forceSessionFetch: true)
    #expect(appState.torrents.isEmpty)

    // Daemon adds hashA at t=10, but the reply is lost.
    clock.advanceTo(offset: 10)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    transport.setTorrentsJSON("[\(torrentA)]")
    transport.setNextAddError(URLError(.timedOut))
    let decision = appState.resolveImportRouting(
      entryPoint: .interactiveSheet,
      explicitServerID: profile.id,
      explicitPaused: true
    )
    guard case .ready(let plan) = decision else {
      Issue.record("Expected ready routing plan")
      return
    }
    do {
      _ = try await appState.addTorrentRouted(
        plan: plan,
        filenameOrMagnet: "magnet:?xt=urn:btih:\(Self.hashA)&dn=Alpha",
        refreshAfterAdd: false
      )
      Issue.record("Expected timeout")
    } catch {
      // Expected
    }

    let record = try #require(appState.batchOperationRecords.first)
    #expect(record.kind == .importTorrent)
    #expect(record.overallStatus == .unknown)

    // Stale empty cache from t=0 must NOT mark the lost import as failed.
    clock.advanceTo(offset: 20)
    let staleReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(!staleReport.hasChanges)
    #expect(staleReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Fresh sync at t=30 containing hashA confirms the import.
    clock.advanceTo(offset: 30)
    await appState.refresh(forceSessionFetch: false)
    clock.advanceTo(offset: 40)
    let freshReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(freshReport.hasChanges)
    #expect(freshReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
  }

  @Test("Frozen-clock same-timestamp cache stays unknown until a strictly newer sync")
  func frozenClockSameTimestampCacheStaysUnknown() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-frozen-clock-sync")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let clock = MutableTestClock(baseTime: 1_750_000_000)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await appState.refresh(forceSessionFetch: true)
    transport.setTorrentsJSON("[]")
    transport.setNextRemoveError(URLError(.timedOut))
    await appState.removeTorrents([appState.torrents[0]], deleteLocalData: false)

    let record = try #require(appState.batchOperationRecords.first)
    let sameTimeReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(!sameTimeReport.hasChanges)
    #expect(sameTimeReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    clock.advanceTo(offset: 1)
    await appState.refresh(forceSessionFetch: false)
    let newerReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(newerReport.hasChanges)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
  }

  @Test("In-flight refresh started before dropped removal cannot authorize reconciliation")
  func inFlightRefreshStartedBeforeRemovalIsDiscarded() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-inflight-refresh")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    actor PollGate {
      private var entered = false
      private var enteredWaiter: CheckedContinuation<Void, Never>?
      private var releaseWaiter: CheckedContinuation<Void, Never>?
      private var released = false

      func markEnteredAndWait() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
          releaseWaiter = continuation
        }
      }

      func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
          enteredWaiter = continuation
        }
      }

      func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
      }
    }

    let clock = MutableTestClock(baseTime: 1_750_000_000)

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await appState.refresh(forceSessionFetch: true)

    // Start a refresh that reads the pre-removal [Alpha] snapshot and pause it mid-flight.
    let gate = PollGate()
    transport.setOnGetTorrents {
      await gate.markEnteredAndWait()
    }
    let inflightRefresh = Task {
      await appState.refresh(forceSessionFetch: false)
    }
    await gate.waitUntilEntered()

    // While that refresh is in flight, remove Alpha with a dropped reply at t=10.
    clock.advanceTo(offset: 10)
    transport.setTorrentsJSON("[]")
    transport.setNextRemoveError(URLError(.timedOut))
    await appState.removeTorrents([appState.torrents[0]], deleteLocalData: false)

    // Let the pre-removal refresh finish at t=20; it must be discarded.
    clock.advanceTo(offset: 20)
    await gate.release()
    await inflightRefresh.value
    transport.setOnGetTorrents(nil)

    let record = try #require(appState.batchOperationRecords.first)
    #expect(appState.lastSuccessfulSyncAt == Date(timeIntervalSince1970: 1_750_000_000))
    let staleReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(!staleReport.hasChanges)
    #expect(staleReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // A fresh post-removal refresh at t=30 confirms removal cleanly.
    clock.advanceTo(offset: 30)
    await appState.refresh(forceSessionFetch: false)
    let confirmedReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(confirmedReport.hasChanges)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
  }

  @Test("pendingForceFullSync blocks cached reconciliation until a full sync completes")
  func pendingForceFullSyncBlocksCachedReconciliation() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-pending-force-full")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let clock = MutableTestClock(baseTime: 1_750_000_000)
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() }
    )

    await appState.refresh(forceSessionFetch: true)
    clock.advanceTo(offset: 10)
    transport.setTorrentsJSON("[]")
    transport.setNextRemoveError(URLError(.timedOut))
    await appState.removeTorrents([appState.torrents[0]], deleteLocalData: false)

    // Simulate a discarded delta sync leaving pendingForceFullSync set alongside a newer
    // lastSuccessfulSyncAt; cached inventory must not be trusted.
    clock.advanceTo(offset: 20)
    appState.lastSuccessfulSyncAt = clock.now()
    appState.pendingForceFullSync = true

    let record = try #require(appState.batchOperationRecords.first)
    let blockedReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(!blockedReport.hasChanges)
    #expect(blockedReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Once a full sync completes and clears pendingForceFullSync, reconciliation confirms.
    clock.advanceTo(offset: 30)
    await appState.refresh(forceSessionFetch: false)
    #expect(!appState.pendingForceFullSync)
    let confirmedReport = try #require(appState.reconcileBatchRecord(record.id))
    #expect(confirmedReport.hasChanges)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
  }

  @Test("Coordinator records reject cached sync and reconcile safely via live fetch")
  func coordinatorRecordsRequireLiveFetchAndFailClosedOnDuplicates() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-coord-live-reconcile")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let clock = MutableTestClock(baseTime: 1_750_000_000)
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let store = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() },
      batchOperationLogStore: store
    )

    // Record written directly by a coordinator (non-nil parentBatchID) at t=10.
    clock.advanceTo(offset: 10)
    let opTime = clock.now()
    let coordinatorRecord = BatchOperationRecord(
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
          failureCategory: .timeout,
          updatedAt: opTime
        )
      ],
      parentBatchID: UUID()
    )
    try store.recordIntent(coordinatorRecord, now: opTime)
    appState.reloadBatchOperationHistory()

    // Even with a newer lastSuccessfulSyncAt stamped by an uninvalidated poll, cached reconcile
    // must refuse coordinator-written records.
    clock.advanceTo(offset: 20)
    await appState.refresh(forceSessionFetch: true)
    let cachedReport = try #require(appState.reconcileBatchRecord(coordinatorRecord.id))
    #expect(!cachedReport.hasChanges)
    #expect(cachedReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Duplicate daemon matches must fail closed rather than falsely confirming removal.
    transport.setTorrentsJSON("[\(torrentA),\(torrentA)]")
    let duplicateReport = try #require(
      await appState.reconcileBatchRecordLive(coordinatorRecord.id))
    #expect(!duplicateReport.hasChanges)
    #expect(duplicateReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Live fetch error must surface a notice and keep the item unknown.
    transport.setTorrentsJSON("[]")
    transport.setNextGetError(URLError(.timedOut))
    let errorReport = try #require(await appState.reconcileBatchRecordLive(coordinatorRecord.id))
    #expect(!errorReport.hasChanges)
    #expect(errorReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Clean live fetch without hashA confirms the removal.
    let liveReport = try #require(await appState.reconcileBatchRecordLive(coordinatorRecord.id))
    #expect(liveReport.hasChanges)
    #expect(liveReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(appState.batchOperationRecords.first?.overallStatus == .confirmed)
  }

  @Test("qBittorrent reconcileBatchRecordLive bypasses warm cache and rejects duplicate entries")
  func qBittorrentReconcileLiveBypassesWarmCacheAndRejectsDuplicates() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-qbit-live-reconcile")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = QBitUndoMockTransport(
      hash: Self.hashA,
      mainDataTags: "movies, PT",
      infoTagsSequence: ["movies, PT"]
    )
    let store = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: store
    )

    // Warm sync/maindata cache with hashA.
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.torrentsByID[TorrentID(Self.hashA)] != nil)

    let record = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .removal,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .unknown,
          failureCategory: .timeout
        )
      ],
      parentBatchID: UUID()
    )
    try store.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    // Duplicate torrents/info entries must fail closed even on qBittorrent.
    let duplicatePayload = """
      [
        {"hash":"\(Self.hashA)","name":"Alpha","tags":"movies","state":"stalledUP","progress":1},
        {"hash":"\(Self.hashA)","name":"Alpha","tags":"movies","state":"stalledUP","progress":1}
      ]
      """
    transport.resetRecordedRequests()
    transport.setCustomInfoPayload(duplicatePayload)
    let dupReport = try #require(await appState.reconcileBatchRecordLive(record.id))
    #expect(transport.recordedRequests.contains { $0.path.hasSuffix("/torrents/info") })
    #expect(!dupReport.hasChanges)
    #expect(dupReport.itemResults.first?.outcome == .unavailable)
    #expect(appState.batchOperationRecords.first?.overallStatus == .unknown)

    // Omitted tags for a labelChange record must fail closed instead of looking like [].
    let labelRecord = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .unknown,
          failureCategory: .timeout,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: [])
        )
      ],
      parentBatchID: UUID()
    )
    try store.recordIntent(labelRecord, now: Date())
    appState.reloadBatchOperationHistory()
    transport.setCustomInfoPayload(
      #"[{"hash":"\#(Self.hashA)","name":"Alpha","state":"stalledUP","progress":1}]"#
    )
    let missingTagsReport = try #require(await appState.reconcileBatchRecordLive(labelRecord.id))
    #expect(!missingTagsReport.hasChanges)
    #expect(missingTagsReport.itemResults.first?.outcome == .unavailable)
    #expect(
      appState.batchOperationRecords.first { $0.id == labelRecord.id }?.overallStatus == .unknown
    )

    // Fresh empty torrents/info bypasses warm cache.torrentsByHash and confirms removal.
    transport.resetRecordedRequests()
    transport.setCustomInfoPayload("[]")
    let confirmedReport = try #require(await appState.reconcileBatchRecordLive(record.id))
    #expect(transport.recordedRequests.contains { $0.path.hasSuffix("/torrents/info") })
    #expect(confirmedReport.hasChanges)
    #expect(confirmedReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(
      appState.batchOperationRecords.first { $0.id == record.id }?.overallStatus == .confirmed
    )
  }

  @Test("updateBatchItems write failure for uncached record invalidates in-flight refresh")
  func updateBatchItemsPersistenceFailureInvalidatesInFlightRefresh() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-write-fail-refresh")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    actor PollGate {
      private var entered = false
      private var enteredWaiter: CheckedContinuation<Void, Never>?
      private var releaseWaiter: CheckedContinuation<Void, Never>?
      private var released = false

      func markEnteredAndWait() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
          releaseWaiter = continuation
        }
      }

      func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
          enteredWaiter = continuation
        }
      }

      func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
      }
    }

    let clock = MutableTestClock(baseTime: 1_750_000_000)
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(torrentA)]")
    let store = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { clock.now() },
      batchOperationLogStore: store
    )

    await appState.refresh(forceSessionFetch: true)

    let gate = PollGate()
    transport.setOnGetTorrents {
      await gate.markEnteredAndWait()
    }
    let inflightRefresh = Task {
      await appState.refresh(forceSessionFetch: false)
    }
    await gate.waitUntilEntered()

    // Simulate a persistence failure on an update whose recordID is not yet in
    // appState.batchOperationRecords (existingRecord == nil).
    clock.advanceTo(offset: 10)
    store.setFailAllWrites(true)
    let unknownRecordID = UUID()
    let unknownItemID = UUID()
    appState.updateBatchItems(
      recordID: unknownRecordID,
      updates: [unknownItemID: BatchOperationItemUpdate(status: .confirmed)]
    )
    #expect(appState.batchHistoryLastError != nil)

    clock.advanceTo(offset: 20)
    await gate.release()
    await inflightRefresh.value
    transport.setOnGetTorrents(nil)

    #expect(appState.lastSuccessfulSyncAt == Date(timeIntervalSince1970: 1_750_000_000))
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

  @Test(
    "Multi-group label undo revalidates the active VPN endpoint after fetching labels",
    arguments: [false, true])
  func labelUndoOnVPNEndpoint(switchToPrimaryDuringFetch: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-vpn")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let vpn = ServerEndpoint(label: "VPN", host: "100.64.5.10", isApproved: true)
    let profile = ServerProfile(
      name: "NAS", host: "192.168.1.10", port: 9091,
      alternativeEndpoints: [vpn], activeEndpointID: vpn.id
    )
    let a = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["movies"])
    let b = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["tv"])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(a),\(b)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)
    await appState.setLabels(["pt"], for: appState.torrents)
    let record = try #require(appState.batchOperationRecords.first)
    #expect(record.matchesServerBinding(profile.profile(using: vpn)))
    #expect(!record.matchesServerBinding(profile))

    let editedA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["pt"])
    let editedB = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["pt"])
    transport.setTorrentsJSON("[\(editedA),\(editedB)]")
    await appState.refresh(forceSessionFetch: false)
    let preview = try #require(appState.prepareLabelUndoPreview(for: record.id))
    try #require(preview.eligibleItems.count == 2)

    if switchToPrimaryDuringFetch {
      // Change only the endpoint so the epoch check cannot mask a stale binding.
      transport.setOnGetTorrents { [weak appState] in
        appState?.profiles[0].activeEndpointID = nil
      }
    }
    transport.resetCalls()
    let didUndo = await appState.applyLabelUndo(preview: preview)
    let calls = transport.calls
    #expect(calls.contains { $0.method == "torrent-get" })
    #expect(calls.allSatisfy { $0.host == vpn.host })
    let writes = calls.filter { $0.method == "torrent-set" }
    let undo = appState.batchOperationRecords.first { $0.isUndoRecord }
    if switchToPrimaryDuringFetch {
      #expect(!didUndo)
      #expect(writes.isEmpty)
      #expect(undo == nil)
      return
    }

    #expect(didUndo)
    #expect(writes.count == 2)
    #expect(
      writes.contains {
        $0.arguments["ids"] as? [Int] == [1] && $0.arguments["labels"] as? [String] == ["movies"]
      })
    #expect(
      writes.contains {
        $0.arguments["ids"] as? [Int] == [2] && $0.arguments["labels"] as? [String] == ["tv"]
      })
    #expect(undo?.serverConnectionToken == record.serverConnectionToken)
    #expect(undo?.statusCounts.confirmed == 2)
  }

  @Test("Label undo skips external daemon edit without intervening refresh")
  func labelUndoReadsFreshDaemonLabelsWithoutRefresh() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-fresh-edit")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let initialA = Self.torrentJSON(
      id: 1, hash: Self.hashA, name: "Alpha", labels: ["movies", "pt"])
    let transport = BatchOpsMockTransport(torrentsJSON: "[\(initialA)]")
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)

    let record = BatchOperationRecord(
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
        )
      ]
    )
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }
    #expect(preview.eligibleItems.count == 1)

    // External edit happens only on the daemon fixture; AppState.torrentsByID still has old B.
    let externalA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["external"])
    transport.setTorrentsJSON("[\(externalA)]")
    transport.resetCalls()

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(!didUndo)
    #expect(!transport.calls.filter { $0.method == "torrent-get" }.isEmpty)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(appState.batchOperationRecords.filter { $0.isUndoRecord }.isEmpty)
  }

  @Test("Multi-group label undo re-fetches subsequent group changed while first group runs")
  func multiGroupUndoRefetchesLaterGroupBeforeDispatch() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-multigroup")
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

    let record = BatchOperationRecord(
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
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }
    #expect(preview.eligibleItems.count == 2)

    // While group 1 (id 1) is dispatched, another client edits group 2 (id 2) externally.
    let updatedA = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: ["movies"])
    let externalB = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["external"])
    transport.setOnSetLabels { [weak transport] ids, _ in
      if ids == [1] {
        transport?.setTorrentsJSON("[\(updatedA),\(externalB)]")
      }
    }
    transport.resetCalls()

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(!didUndo)

    let setCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.arguments["ids"] as? [Int] == [1])
    #expect(setCalls.first?.arguments["labels"] as? [String] == ["movies"])

    let updatedOriginal = appState.batchOperationRecords.first { $0.id == record.id }
    #expect(updatedOriginal?.items[0].isUndone == true)
    #expect(updatedOriginal?.items[1].isUndone == false)

    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.items[0].status == .confirmed)
    #expect(undoRecord?.items[1].status == .skipped)
    #expect(undoRecord?.items[1].failureCategory == .staleTarget)
  }

  @Test("Label undo skips missing, duplicate, label-omitted, and unreadable daemon responses")
  func labelUndoSkipsMissingDuplicateAndUnverifiableResponses() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-unverifiable")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let a = Self.torrentJSON(id: 1, hash: Self.hashA, name: "Alpha", labels: [])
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

    let recordA = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: [])
        )
      ]
    )
    let recordB = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashB),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["tv"], target: ["tv", "pt"])
        )
      ]
    )
    try appState.batchOperationLogStore.recordIntent(recordA, now: Date())
    try appState.batchOperationLogStore.recordIntent(recordB, now: Date())
    appState.reloadBatchOperationHistory()

    guard let previewA = appState.prepareLabelUndoPreview(for: recordA.id),
      let previewB = appState.prepareLabelUndoPreview(for: recordB.id)
    else {
      Issue.record("Expected previews")
      return
    }

    // 1. Omitted `labels` field must NOT match target [] as empty labels.
    let omittedLabelsA = """
      {
        "id": 1,
        "hashString": "\(Self.hashA)",
        "name": "Alpha",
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
        "trackerStats": []
      }
      """
    transport.setTorrentsJSON("[\(omittedLabelsA),\(b)]")
    transport.resetCalls()
    #expect(await appState.applyLabelUndo(preview: previewA) == false)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)

    // 2. Missing hash on daemon must skip without writing.
    transport.setTorrentsJSON("[\(b)]")
    transport.resetCalls()
    #expect(await appState.applyLabelUndo(preview: previewA) == false)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)

    // 3. Duplicate hash response on daemon must skip without writing.
    transport.setTorrentsJSON("[\(b),\(b)]")
    transport.resetCalls()
    #expect(await appState.applyLabelUndo(preview: previewB) == false)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)

    // 4. Transport read failure must skip without falling back to torrentsByID.
    transport.setTorrentsJSON("[\(b)]")
    transport.setNextGetError(URLError(.timedOut))
    transport.resetCalls()
    #expect(await appState.applyLabelUndo(preview: previewB) == false)
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
  }

  @Test("Multi-group undo skips group 2 when group 2 read fails or goes missing in flight")
  func multiGroupUndoSkipsUnverifiableSecondGroup() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-mg-read-fail")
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

    let record = BatchOperationRecord(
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
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }

    transport.setOnSetLabels { [weak transport] ids, _ in
      if ids == [1] {
        transport?.setNextGetError(URLError(.timedOut))
      }
    }
    transport.resetCalls()

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(!didUndo)

    let setCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.arguments["ids"] as? [Int] == [1])

    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.items[0].status == .confirmed)
    #expect(undoRecord?.items[1].status == .skipped)
    #expect(undoRecord?.items[1].failureCategory == .unverifiedTarget)
  }

  @Test("Partial initialFetch skip records skipped items and returns false")
  func partialInitialFetchSkipRecordsSkippedAndReturnsFalse() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-partial-init")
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

    let record = BatchOperationRecord(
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
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }
    #expect(preview.eligibleItems.count == 2)

    // External edit changes only hashB in daemon fixture with no intervening refresh.
    let externalB = Self.torrentJSON(id: 2, hash: Self.hashB, name: "Beta", labels: ["external"])
    transport.setTorrentsJSON("[\(a),\(externalB)]")
    transport.resetCalls()

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(!didUndo)

    let setCalls = transport.calls.filter { $0.method == "torrent-set" }
    #expect(setCalls.count == 1)
    #expect(setCalls.first?.arguments["ids"] as? [Int] == [1])
    #expect(setCalls.first?.arguments["labels"] as? [String] == ["movies"])

    let updatedOriginal = appState.batchOperationRecords.first { $0.id == record.id }
    #expect(updatedOriginal?.items[0].isUndone == true)
    #expect(updatedOriginal?.items[1].isUndone == false)

    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.items.count == 2)
    let confirmedItem = undoRecord?.items.first { $0.torrentID == TorrentID(Self.hashA) }
    let skippedItem = undoRecord?.items.first { $0.torrentID == TorrentID(Self.hashB) }
    #expect(confirmedItem?.status == .confirmed)
    #expect(skippedItem?.status == .skipped)
    #expect(skippedItem?.failureCategory == .staleTarget)
  }

  @Test("qBittorrent undo removes exact fresh tag even with stale cache and syncGeneration bump")
  func qBittorrentUndoIgnoresStaleCacheAndHandlesSyncGenerationBump() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-qbit-stale")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = QBitUndoMockTransport(
      hash: Self.hashA,
      mainDataTags: "movies, PT",
      infoTagsSequence: ["movies, PT", "movies, PT"]
    )
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)
    #expect(appState.connectionState.isConnected)
    #expect(appState.hasCompletedFullTorrentSync)

    let record = BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.hashA),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: ["movies", "PT"])
        )
      ]
    )
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }
    #expect(preview.eligibleItems.count == 1)

    // Make backend cache stale (missing "pt") without updating AppState preview,
    // and trigger a concurrent sync/maindata tick during the first torrents/info fetch.
    transport.setMainDataTags("movies")
    await appState.refresh(forceSessionFetch: false)
    transport.resetRecordedRequests()
    transport.setOnInfoRequest { [weak appState] callIndex in
      guard callIndex == 1, let appState else { return }
      await appState.refresh(forceSessionFetch: false)
    }

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(didUndo)

    let syncCalls = transport.recordedRequests.filter { $0.path.hasSuffix("/sync/maindata") }
    #expect(!syncCalls.isEmpty)
    let removeCalls = transport.recordedRequests.filter {
      $0.path.hasSuffix("/torrents/removeTags")
    }
    #expect(removeCalls.count == 1)
    #expect(removeCalls.first?.body.contains("tags=PT") == true)

    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.items.first?.status == .confirmed)
    let updatedOriginal = appState.batchOperationRecords.first { $0.id == record.id }
    #expect(updatedOriginal?.items.first?.isUndone == true)
  }

  @Test("qBittorrent undo fails closed if tags diverge between preflight read and write read")
  func qBittorrentUndoFailsClosedOnMidWriteDivergence() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "batch-undo-qbit-diverge")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = QBitUndoMockTransport(
      hash: Self.hashA,
      mainDataTags: "movies, pt",
      infoTagsSequence: ["movies, pt", "external"]
    )
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await appState.refresh(forceSessionFetch: true)

    let record = BatchOperationRecord(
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
        )
      ]
    )
    try appState.batchOperationLogStore.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let preview = appState.prepareLabelUndoPreview(for: record.id) else {
      Issue.record("Expected undo preview")
      return
    }
    transport.resetRecordedRequests()

    let didUndo = await appState.applyLabelUndo(preview: preview)
    #expect(!didUndo)
    #expect(transport.recordedRequests.filter { $0.path.hasSuffix("/torrents/removeTags") }.isEmpty)
    #expect(transport.recordedRequests.filter { $0.path.hasSuffix("/torrents/addTags") }.isEmpty)

    let undoRecord = appState.batchOperationRecords.first { $0.isUndoRecord }
    #expect(undoRecord?.items.first?.status == .skipped)
    #expect(undoRecord?.items.first?.failureCategory == .staleTarget)
    let updatedOriginal = appState.batchOperationRecords.first { $0.id == record.id }
    #expect(updatedOriginal?.items.first?.isUndone == false)
  }
}

private final class QBitUndoMockTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let path: String
    let body: String
  }

  private let lock = NSLock()
  private let hash: String
  private var mainDataTags: String
  private var infoTagsSequence: [String]
  private var infoCallCount = 0
  private var rid = 1
  private var requests: [RecordedRequest] = []
  private var onInfoRequest: (@Sendable (Int) async -> Void)?
  private var customInfoPayload: String?

  init(hash: String, mainDataTags: String, infoTagsSequence: [String]) {
    self.hash = hash
    self.mainDataTags = mainDataTags
    self.infoTagsSequence = infoTagsSequence
  }

  var recordedRequests: [RecordedRequest] {
    lock.withLock { requests }
  }

  func resetRecordedRequests() {
    lock.withLock {
      requests.removeAll()
      infoCallCount = 0
    }
  }

  func setMainDataTags(_ tags: String) {
    lock.withLock { mainDataTags = tags }
  }

  func setOnInfoRequest(_ hook: (@Sendable (Int) async -> Void)?) {
    lock.withLock { onInfoRequest = hook }
  }

  func setCustomInfoPayload(_ payload: String?) {
    lock.withLock { customInfoPayload = payload }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let path = request.url?.path ?? ""
    let bodyString = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    guard let url = request.url else {
      throw URLError(.badURL)
    }

    let snapshot = lock.withLock {
      () -> (String, String, Int, Int, (@Sendable (Int) async -> Void)?, String?) in
      requests.append(RecordedRequest(path: path, body: bodyString))
      var currentInfoTags = infoTagsSequence.last ?? mainDataTags
      var callIdx = 0
      var hook: (@Sendable (Int) async -> Void)?
      if path.hasSuffix("/torrents/info") {
        callIdx = infoCallCount + 1
        infoCallCount = callIdx
        if callIdx - 1 < infoTagsSequence.count {
          currentInfoTags = infoTagsSequence[callIdx - 1]
        }
        hook = onInfoRequest
      }
      var currentRid = rid
      if path.hasSuffix("/sync/maindata") {
        rid += 1
        currentRid = rid
      }
      return (mainDataTags, currentInfoTags, callIdx, currentRid, hook, customInfoPayload)
    }

    if let hook = snapshot.4 {
      await hook(snapshot.2)
    }

    let headers: [String: String]?
    let payload: String
    if path.hasSuffix("/auth/login") {
      headers = ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      payload = "Ok."
    } else if path.hasSuffix("/app/webapiVersion") {
      headers = nil
      payload = "2.9.3"
    } else if path.hasSuffix("/app/version") {
      headers = nil
      payload = "v4.6.7"
    } else if path.hasSuffix("/transfer/speedLimitsMode") {
      headers = nil
      payload = "0"
    } else if path.hasSuffix("/transfer/info") {
      headers = nil
      payload = #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
    } else if path.hasSuffix("/app/preferences") {
      headers = nil
      payload = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
    } else if path.hasSuffix("/sync/maindata") {
      headers = nil
      let isFullUpdate = (snapshot.3 <= 2)
      let torrentsSection =
        isFullUpdate
        ? """
        "torrents": {
          "\(hash)": {
            "name": "Alpha",
            "tags": "\(snapshot.0)",
            "state": "stalledUP",
            "progress": 1
          }
        }
        """
        : """
        "torrents": {
          "\(hash)": {
            "tags": "\(snapshot.0)"
          }
        }
        """
      payload = """
        {
          "rid": \(snapshot.3),
          "full_update": \(isFullUpdate ? "true" : "false"),
          \(torrentsSection)
        }
        """
    } else if path.hasSuffix("/torrents/info") {
      headers = nil
      payload =
        snapshot.5
          ?? """
          [
            {
              "hash": "\(hash)",
              "name": "Alpha",
              "tags": "\(snapshot.1)",
              "state": "stalledUP",
              "progress": 1
            }
          ]
          """
    } else {
      headers = nil
      payload = ""
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(payload.utf8), response)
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

private final class MutableTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private let baseTime: TimeInterval
  private var current: Date

  init(baseTime: TimeInterval) {
    self.baseTime = baseTime
    self.current = Date(timeIntervalSince1970: baseTime)
  }

  func now() -> Date {
    lock.withLock { current }
  }

  func advanceTo(offset: TimeInterval) {
    lock.withLock {
      current = Date(timeIntervalSince1970: baseTime + offset)
    }
  }
}
