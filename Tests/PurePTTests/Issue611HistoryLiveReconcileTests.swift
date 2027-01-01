import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor ReconcileTestGate {
  private var entered = false
  private var released = false
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func markEnteredAndWait() async {
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
    if released { return }
    await withCheckedContinuation { continuation in
      releaseWaiters.append(continuation)
    }
  }

  func waitUntilEntered(timeoutSeconds: Double = 30) async throws {
    if entered { return }
    let didEnter = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitEntered()
        return true
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeoutSeconds))
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      return first
    }
    if !didEnter {
      throw Issue611TestError.timedOut
    }
  }

  private func awaitEntered() async {
    if entered { return }
    await withCheckedContinuation { continuation in
      enteredWaiters.append(continuation)
    }
  }

  func release() {
    released = true
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private enum Issue611TestError: Error {
  case timedOut
}

private final class Issue611TransmissionMock: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedMethods: [String] = []
  private var torrentsArray: [[String: Any]]
  private var nextGetError: (any Error)?
  private var onGetTorrents: (@Sendable () async -> Void)?

  init(torrentsJSON: String = "[]") {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArray =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var methods: [String] {
    lock.withLock { recordedMethods }
  }

  var getTorrentCount: Int {
    lock.withLock { recordedMethods.filter { $0 == "torrent-get" }.count }
  }

  func resetMethods() {
    lock.withLock { recordedMethods.removeAll() }
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsArray =
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }
  }

  func setNextGetError(_ error: (any Error)?) {
    lock.withLock { nextGetError = error }
  }

  func setOnGetTorrents(_ hook: (@Sendable () async -> Void)?) {
    lock.withLock { onGetTorrents = hook }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let snapshot = lock.withLock {
      recordedMethods.append(method)
      let err = method == "torrent-get" ? nextGetError : nil
      if method == "torrent-get" { nextGetError = nil }
      return (torrents: torrentsArray, getError: err, hook: onGetTorrents)
    }

    if method == "torrent-get", let hook = snapshot.hook {
      await hook()
    }
    if let err = snapshot.getError {
      throw err
    }

    let url = try #require(request.url)
    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
    )
    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "version": "4.0.6",
          "rpc-version": 17,
          "rpc-version-minimum": 14,
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "download-dir": "/downloads",
        ],
      ]
    case "torrent-get":
      payload = [
        "result": "success",
        "arguments": ["torrents": snapshot.torrents],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

private final class Issue611QBitMock: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var mainDataState: String
  private var infoPayload: String
  private let hash: String

  init(hash: String, mainDataState: String, infoPayload: String) {
    self.hash = hash
    self.mainDataState = mainDataState
    self.infoPayload = infoPayload
  }

  var recordedPaths: [String] {
    lock.withLock { paths }
  }

  func resetPaths() {
    lock.withLock { paths.removeAll() }
  }

  func setInfoPayload(_ payload: String) {
    lock.withLock { infoPayload = payload }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path
    let snapshot = lock.withLock {
      paths.append(path)
      return (mainDataState, infoPayload)
    }

    var headers: [String: String] = ["Content-Type": "application/json"]
    let body: String
    if path.hasSuffix("/auth/login") {
      headers["Set-Cookie"] = "SID=test-sid; Path=/; HttpOnly"
      body = "Ok."
    } else if path.hasSuffix("/app/version") {
      body = "v5.0.0"
    } else if path.hasSuffix("/app/webapiVersion") {
      body = "2.11.2"
    } else if path.hasSuffix("/transfer/speedLimitsMode") {
      body = "0"
    } else if path.hasSuffix("/transfer/info") {
      body = #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
    } else if path.hasSuffix("/app/preferences") {
      body = #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
    } else if path.hasSuffix("/sync/maindata") {
      body = """
        {
          "rid": 1,
          "full_update": true,
          "server_state": {"free_space_on_disk": 1000000},
          "torrents": {
            "\(hash)": {
              "hash": "\(hash)",
              "name": "Alpha",
              "state": "\(snapshot.0)",
              "progress": 1,
              "size": 1024,
              "tags": ""
            }
          }
        }
        """
    } else if path.hasSuffix("/torrents/info") {
      body = snapshot.1
    } else {
      body = "{}"
    }

    let response = try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
    )
    return (Data(body.utf8), response)
  }
}

@Suite("Issue #611 Operation History live reconciliation", .serialized)
@MainActor
struct Issue611HistoryLiveReconcileTests {
  private static let hashA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  private static let hashB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  private static func torrentJSON(id: Int, hash: String, status: Int) -> String {
    #"{"id":\#(id),"hashString":"\#(hash)","name":"T\#(id)","status":\#(status),"labels":[]}"#
  }

  private static func makePauseCoordinatorRecord(
    profile: ServerProfile,
    items: [BatchOperationItem],
    parentBatchID: UUID = UUID(),
    createdAt: Date = Date()
  ) -> BatchOperationRecord {
    BatchOperationRecord(
      createdAt: createdAt,
      updatedAt: createdAt,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: items,
      parentBatchID: parentBatchID
    )
  }

  @Test("Row live reconcile clears lost Fleet pause reply without replaying mutations")
  func rowLiveReconcileClearsLostFleetPauseReplyAndUpdatesRetryEligibility() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-row-pause")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Seedbox", host: "127.0.0.1", port: 9091)
      let seedingA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 6)
      let seedingB = Self.torrentJSON(id: 2, hash: Self.hashB, status: 6)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(seedingA),\(seedingB)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )

      // Lose Fleet pause reply for hashA while hashB explicitly failed.
      let record = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [
          BatchOperationItem(
            torrentID: TorrentID(Self.hashA),
            status: .unknown,
            failureCategory: .timeout
          ),
          BatchOperationItem(
            torrentID: TorrentID(Self.hashB),
            status: .failed,
            failureCategory: .rpcRejected
          ),
        ]
      )
      try store.recordIntent(record, now: record.createdAt)

      // Reopen history with the affected server selected and connected.
      await appState.refresh(forceSessionFetch: true)
      appState.openBatchHistorySheet()
      appState.reloadBatchOperationHistory()
      #expect(appState.pendingBatchReconciliationCount == 1)
      #expect(appState.retryEligibility(for: record) == .blockedReconciliationRequired)

      // Sync cache helper still refuses coordinator records.
      let cachedReport = try #require(appState.reconcileBatchRecord(record.id))
      #expect(!cachedReport.hasChanges)
      #expect(appState.pendingBatchReconciliationCount == 1)

      // Live daemon now shows hashA paused (0) and hashB still seeding (6).
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      transport.setTorrentsJSON("[\(pausedA),\(seedingB)]")

      // Refresh schedules a background port-test. Finish it before recording reconciliation RPCs.
      await appState.portTestTask?.value
      transport.resetMethods()

      let report = try #require(await appState.reconcileBatchRecordLive(record.id))
      #expect(report.hasChanges)
      #expect(report.itemResults.first?.outcome == .confirmedByLiveState)
      #expect(appState.pendingBatchReconciliationCount == 0)

      let updated = try #require(appState.batchOperationRecords.first { $0.id == record.id })
      #expect(!updated.needsReconciliation)
      #expect(updated.items.first { $0.torrentID == TorrentID(Self.hashA) }?.status == .confirmed)
      #expect(updated.items.first { $0.torrentID == TorrentID(Self.hashB) }?.status == .failed)
      #expect(
        appState.retryEligibility(for: updated) == .allowed(torrentIDs: [TorrentID(Self.hashB)])
      )

      // Strictly read-only: no pause/stop/mutation RPC was replayed.
      #expect(transport.methods == ["torrent-get"])
      #expect(!appState.isAnyBatchHistoryReconciling)
      #expect(appState.batchHistoryReconciliationNotice?.style == .success)
    }
  }

  @Test("Bulk live reconcile clears connected server records and guides on unselected server")
  func bulkLiveReconcileHandlesConnectedAndUnselectedRecordsWithoutMutations() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-bulk-pause")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profileA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
      let profileB = ServerProfile(name: "Server B", host: "127.0.0.2", port: 9091)
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profileA, profileB],
        selectedProfileID: profileA.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )

      let recordA = Self.makePauseCoordinatorRecord(
        profile: profileA,
        items: [
          BatchOperationItem(
            torrentID: TorrentID(Self.hashA),
            status: .unknown,
            failureCategory: .timeout
          )
        ]
      )
      let recordB = Self.makePauseCoordinatorRecord(
        profile: profileB,
        items: [
          BatchOperationItem(
            torrentID: TorrentID(Self.hashB),
            status: .unknown,
            failureCategory: .timeout
          )
        ]
      )
      try store.recordIntent(recordA, now: recordA.createdAt)
      try store.recordIntent(recordB, now: recordB.createdAt)

      await appState.refresh(forceSessionFetch: true)
      appState.openBatchHistorySheet()
      appState.reloadBatchOperationHistory()
      #expect(appState.pendingBatchReconciliationCount == 2)

      // Synchronous bulk helper remains intact and leaves both coordinator records pending.
      #expect(appState.reconcileAllPendingBatchRecords() == 0)
      #expect(appState.pendingBatchReconciliationCount == 2)

      await appState.portTestTask?.value
      transport.resetMethods()
      let updatedCount = await appState.reconcileAllPendingBatchRecordsLive()
      #expect(updatedCount == 1)
      #expect(appState.pendingBatchReconciliationCount == 1)
      #expect(
        appState.batchOperationRecords.first { $0.id == recordA.id }?.overallStatus == .confirmed
      )
      #expect(
        appState.batchOperationRecords.first { $0.id == recordB.id }?.overallStatus == .unknown
      )
      #expect(
        appState.retryEligibility(
          for: try #require(appState.batchOperationRecords.first { $0.id == recordA.id })
        ) == .blockedNoRetryableItems
      )
      #expect(transport.methods == ["torrent-get"])
      #expect(appState.batchHistoryReconciliationNotice?.style == .warning)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("other server") == true
      )
    }
  }

  @Test("Unselected, disconnected, changed, non-canonical, and manual records explain why")
  func unavailableAndUnverifiableRecordsSurfaceClearGuidance() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-guidance")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profileA = ServerProfile(name: "Alpha", host: "127.0.0.1", port: 9091)
      let profileB = ServerProfile(name: "Beta", host: "127.0.0.2", port: 9091)
      let removedProfile = ServerProfile(name: "Gone", host: "127.0.0.3", port: 9091)
      let transport = Issue611TransmissionMock(torrentsJSON: "[]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profileA, profileB],
        selectedProfileID: profileA.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )

      let unselectedRecord = Self.makePauseCoordinatorRecord(
        profile: profileB,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashB), status: .unknown)]
      )
      let nonCanonicalRecord = Self.makePauseCoordinatorRecord(
        profile: profileA,
        items: [BatchOperationItem(torrentID: .fallback(transmissionID: 42), status: .unknown)]
      )
      let manualRecord = BatchOperationRecord(
        createdAt: Date(),
        serverID: profileA.id,
        serverEngine: profileA.engine,
        serverConnectionToken: profileA.fleetConnectionToken,
        kind: .reannounce,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)],
        parentBatchID: UUID()
      )
      let removedServerRecord = Self.makePauseCoordinatorRecord(
        profile: removedProfile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      for rec in [unselectedRecord, nonCanonicalRecord, manualRecord, removedServerRecord] {
        try store.recordIntent(rec, now: rec.createdAt)
      }
      appState.reloadBatchOperationHistory()

      // Disconnected server A.
      _ = await appState.reconcileBatchRecordLive(manualRecord.id)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("Connect to Alpha") == true)
      #expect(appState.actionNotice?.message.contains("Connect to Alpha") == true)

      // Unselected server B.
      await appState.refresh(forceSessionFetch: true)
      await appState.portTestTask?.value
      transport.resetMethods()
      _ = await appState.reconcileBatchRecordLive(unselectedRecord.id)
      #expect(appState.batchHistoryReconciliationNotice?.message.contains("Select Beta") == true)
      #expect(transport.methods.isEmpty)

      // Non-canonical ID record.
      _ = await appState.reconcileBatchRecordLive(nonCanonicalRecord.id)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("canonical infohash") == true
      )
      #expect(transport.methods.isEmpty)

      // Manual-verification kind (.reannounce).
      _ = await appState.reconcileBatchRecordLive(manualRecord.id)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("cannot be verified") == true
      )
      #expect(transport.methods.isEmpty)

      // Removed server record marks profileChanged and explains why.
      let removedReport = try #require(
        await appState.reconcileBatchRecordLive(removedServerRecord.id)
      )
      #expect(removedReport.hasChanges)
      #expect(removedReport.itemResults.first?.outcome == .serverChanged)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("profile changed") == true
      )

      // Clear notice works cleanly.
      appState.clearBatchHistoryReconciliationNotice()
      #expect(appState.batchHistoryReconciliationNotice == nil)
    }
  }

  @Test("Ambiguous duplicates and live fetch errors fail closed with clear feedback")
  func ambiguousDuplicatesAndFetchErrorsFailClosedWithNotice() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-fail-closed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA),\(pausedA)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      let record = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(record, now: record.createdAt)
      await appState.refresh(forceSessionFetch: true)
      appState.reloadBatchOperationHistory()

      // Duplicate entries must fail closed.
      let dupReport = try #require(await appState.reconcileBatchRecordLive(record.id))
      #expect(!dupReport.hasChanges)
      #expect(dupReport.itemResults.first?.outcome == .unavailable)
      #expect(appState.batchHistoryReconciliationNotice?.message.contains("ambiguous") == true)

      // Fetch error must fail closed and reset in-flight flags.
      transport.setNextGetError(URLError(.timedOut))
      let errReport = try #require(await appState.reconcileBatchRecordLive(record.id))
      #expect(!errReport.hasChanges)
      #expect(errReport.itemResults.first?.outcome == .unavailable)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("Could not fetch live state")
          == true
      )
      #expect(!appState.isAnyBatchHistoryReconciling)
      #expect(!appState.isReconcilingBatchRecord(record.id))
    }
  }

  @Test("qBittorrent live reconcile bypasses warm cache to confirm Fleet pause")
  func qbittorrentLiveReconcileBypassesWarmCacheForPause() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-qbit-pause")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(
        name: "qBit",
        host: "127.0.0.1",
        port: 8080,
        rpcPath: "/",
        username: "admin",
        password: "secret",
        engine: .qbittorrent
      )
      let infoPaused = """
        [{"hash":"\(Self.hashA)","name":"Alpha","state":"stoppedUP","progress":1,"tags":""}]
        """
      let transport = Issue611QBitMock(
        hash: Self.hashA,
        mainDataState: "stalledUP",
        infoPayload: infoPaused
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
      let record = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(record, now: record.createdAt)

      // Warm cache reports stalledUP (not paused).
      await appState.refresh(forceSessionFetch: true)
      appState.reloadBatchOperationHistory()
      #expect(appState.torrentsByID[TorrentID(Self.hashA)]?.status.isPaused == false)

      transport.resetPaths()
      let updated = await appState.reconcileAllPendingBatchRecordsLive()
      #expect(updated == 1)
      #expect(transport.recordedPaths.contains { $0.hasSuffix("/torrents/info") })
      #expect(!transport.recordedPaths.contains { $0.hasSuffix("/torrents/stop") })
      #expect(!transport.recordedPaths.contains { $0.hasSuffix("/torrents/pause") })
      #expect(appState.pendingBatchReconciliationCount == 0)
      #expect(
        appState.batchOperationRecords.first { $0.id == record.id }?.overallStatus == .confirmed
      )
    }
  }

  @Test("In-flight guards prevent concurrent row and bulk live reconciliations")
  func inFlightGuardPreventsDoubleRunAndResetsOnCompletion() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-inflight")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
    let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA)]")
    let store = InMemoryBatchOperationLogStore()
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: store
    )
    let record = Self.makePauseCoordinatorRecord(
      profile: profile,
      items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
    )
    try store.recordIntent(record, now: record.createdAt)
    await appState.refresh(forceSessionFetch: true)
    appState.reloadBatchOperationHistory()

    let gate = ReconcileTestGate()
    transport.resetMethods()
    transport.setOnGetTorrents {
      await gate.markEnteredAndWait()
    }

    let firstTask = Task {
      await appState.reconcileBatchRecordLive(record.id)
    }
    try await gate.waitUntilEntered(timeoutSeconds: 30)

    #expect(appState.isReconcilingBatchRecord(record.id))
    #expect(appState.isAnyBatchHistoryReconciling)

    // Duplicate row click and bulk click must short-circuit without new RPCs.
    let dupRow = await appState.reconcileBatchRecordLive(record.id)
    let dupBulk = await appState.reconcileAllPendingBatchRecordsLive()
    #expect(dupRow == nil)
    #expect(dupBulk == 0)
    #expect(transport.getTorrentCount == 1)

    await gate.release()
    let report = try #require(await firstTask.value)
    transport.setOnGetTorrents(nil)

    #expect(report.hasChanges)
    #expect(!appState.isReconcilingBatchRecord(record.id))
    #expect(!appState.isAnyBatchHistoryReconciling)
    #expect(appState.pendingBatchReconciliationCount == 0)
  }

  @Test(
    "Bulk reconcile reports profile changed, disconnected plural, and mixed outcomes accurately")
  func bulkReconcileMetadataOnlyDisconnectedAndMixedNotices() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-bulk-notices")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profileA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
      let profileB = ServerProfile(name: "Server B", host: "127.0.0.2", port: 9091)
      let removedProfile = ServerProfile(name: "Removed", host: "127.0.0.3", port: 9091)
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profileA, profileB],
        selectedProfileID: profileA.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )

      // 1. Bulk run against a fresh removed-server record (reconciledAt == nil, timeout).
      let removedRecord = Self.makePauseCoordinatorRecord(
        profile: removedProfile,
        items: [
          BatchOperationItem(
            torrentID: TorrentID(Self.hashA),
            status: .unknown,
            failureCategory: .timeout
          )
        ]
      )
      try store.recordIntent(removedRecord, now: removedRecord.createdAt)
      appState.reloadBatchOperationHistory()

      let changedUpdated = await appState.reconcileAllPendingBatchRecordsLive()
      #expect(changedUpdated == 1)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("profile changed") == true
      )
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("Reconciled") == false
      )

      // 2. Bulk run with two disconnected records on Server A uses plural copy.
      try store.clearAll()
      let disc1 = Self.makePauseCoordinatorRecord(
        profile: profileA,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      let disc2 = Self.makePauseCoordinatorRecord(
        profile: profileA,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashB), status: .unknown)]
      )
      try store.recordIntent(disc1, now: disc1.createdAt)
      try store.recordIntent(disc2, now: disc2.createdAt)
      appState.reloadBatchOperationHistory()

      #expect(await appState.reconcileAllPendingBatchRecordsLive() == 0)
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Connect to Server A to reconcile 2 records."
      )

      // Single disconnected record on Server A uses singular copy.
      try store.clearAll()
      try store.recordIntent(disc1, now: disc1.createdAt)
      appState.reloadBatchOperationHistory()
      #expect(await appState.reconcileAllPendingBatchRecordsLive() == 0)
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Connect to Server A to reconcile this record."
      )

      // 3. Mixed resolved + unselected + removed server reports total remaining attention count.
      try store.clearAll()
      let unselectedB = Self.makePauseCoordinatorRecord(
        profile: profileB,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashB), status: .unknown)]
      )
      let removed2 = Self.makePauseCoordinatorRecord(
        profile: removedProfile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(disc1, now: disc1.createdAt)
      try store.recordIntent(unselectedB, now: unselectedB.createdAt)
      try store.recordIntent(removed2, now: removed2.createdAt)
      await appState.refresh(forceSessionFetch: true)
      appState.reloadBatchOperationHistory()

      _ = await appState.reconcileAllPendingBatchRecordsLive()
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Reconciled 1 record(s); 2 still need attention."
      )
    }
  }

  @Test("Persistence failures are surfaced standalone and when mixed with resolved records")
  func persistenceFailuresAreSurfacedWithoutMasking() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-persist-fail")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )

      let rec1 = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(rec1, now: rec1.createdAt)
      await appState.refresh(forceSessionFetch: true)
      appState.reloadBatchOperationHistory()

      // Standalone persistence failure.
      store.setFailAllWrites(true)
      let standaloneReport = try #require(await appState.reconcileBatchRecordLive(rec1.id))
      #expect(!standaloneReport.hasChanges)
      #expect(
        appState.batchHistoryReconciliationNotice?.message.contains("Could not persist") == true
      )
      #expect(appState.pendingBatchReconciliationCount == 1)

      // Bulk mixed: first record saves, second record fails persistence.
      store.setFailAllWrites(false)
      let rec2 = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(rec2, now: rec2.createdAt)
      appState.reloadBatchOperationHistory()

      let failAfterFirst = FailingOnSecondReplaceStore(backing: store)
      let mixedState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: failAfterFirst
      )
      await mixedState.refresh(forceSessionFetch: true)
      mixedState.reloadBatchOperationHistory()

      let updatedCount = await mixedState.reconcileAllPendingBatchRecordsLive()
      #expect(updatedCount == 1)
      #expect(
        mixedState.batchHistoryReconciliationNotice?.message
          == "Reconciled 1 record(s), but could not save 1."
      )
    }
  }

  @Test("Mid-flight server epoch change aborts row and bulk reconciliation safely")
  func midFlightEpochChangeAbortsReconciliationSafely() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue611-epoch-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let otherProfile = ServerProfile(name: "Other", host: "127.0.0.2", port: 9091)
      let pausedA = Self.torrentJSON(id: 1, hash: Self.hashA, status: 0)
      let transport = Issue611TransmissionMock(torrentsJSON: "[\(pausedA)]")
      let store = InMemoryBatchOperationLogStore()
      let appState = AppState(
        profiles: [profile, otherProfile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      let rec1 = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      let rec2 = Self.makePauseCoordinatorRecord(
        profile: profile,
        items: [BatchOperationItem(torrentID: TorrentID(Self.hashA), status: .unknown)]
      )
      try store.recordIntent(rec1, now: rec1.createdAt)
      try store.recordIntent(rec2, now: rec2.createdAt)
      await appState.refresh(forceSessionFetch: true)
      appState.reloadBatchOperationHistory()

      // Row reconcile with mid-flight profile switch bumping connectionEpoch.
      let rowGate = ReconcileTestGate()
      transport.setOnGetTorrents { await rowGate.markEnteredAndWait() }
      let rowTask = Task { await appState.reconcileBatchRecordLive(rec1.id) }
      try await rowGate.waitUntilEntered(timeoutSeconds: 30)
      appState.selectProfile(otherProfile.id)
      await rowGate.release()
      let rowReport = try #require(await rowTask.value)
      transport.setOnGetTorrents(nil)
      #expect(!rowReport.hasChanges)
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Server changed during reconciliation; no outcomes were updated."
      )
      #expect(!appState.isReconcilingBatchRecord(rec1.id))

      // Switch back and reconnect before testing bulk mid-flight profile switch.
      appState.selectProfile(profile.id)
      await appState.refresh(forceSessionFetch: true)

      let bulkGate = ReconcileTestGate()
      transport.resetMethods()
      transport.setOnGetTorrents { await bulkGate.markEnteredAndWait() }
      let bulkTask = Task { await appState.reconcileAllPendingBatchRecordsLive() }
      try await bulkGate.waitUntilEntered(timeoutSeconds: 30)
      appState.selectProfile(otherProfile.id)
      await bulkGate.release()
      let bulkUpdated = await bulkTask.value
      transport.setOnGetTorrents(nil)

      #expect(bulkUpdated == 0)
      #expect(transport.getTorrentCount == 1)
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Server changed during reconciliation; no outcomes were updated."
      )
      #expect(!appState.isAnyBatchHistoryReconciling)
      #expect(appState.pendingBatchReconciliationCount == 2)
    }
  }
}

private final class FailingOnSecondReplaceStore: BatchOperationLogStoring, @unchecked Sendable {
  private let lock = NSLock()
  private let backing: InMemoryBatchOperationLogStore
  private var replaceCount = 0

  init(backing: InMemoryBatchOperationLogStore) {
    self.backing = backing
  }

  var loadError: String? { backing.loadError }
  func loadAll() -> [BatchOperationRecord] { backing.loadAll() }
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy { backing.loadRetentionPolicy() }

  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try backing.updateRetentionPolicy(policy, now: now)
  }

  func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    try backing.recordIntent(record, now: now)
  }

  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    try backing.updateItemStatuses(recordID: recordID, updates: updates, now: now)
  }

  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    let shouldFail = lock.withLock {
      replaceCount += 1
      return replaceCount >= 2
    }
    if shouldFail {
      throw NSError(
        domain: "Issue611Test", code: 42,
        userInfo: [
          NSLocalizedDescriptionKey: "Disk full"
        ])
    }
    try backing.replaceRecord(record, now: now)
  }

  @discardableResult
  func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try backing.markRestartPendingAsUnknown(now: now)
  }

  func clearAll() throws { try backing.clearAll() }
  func clear(olderThan cutoff: Date) throws { try backing.clear(olderThan: cutoff) }
  func pruneExpired(now: Date) throws { try backing.pruneExpired(now: now) }
}
