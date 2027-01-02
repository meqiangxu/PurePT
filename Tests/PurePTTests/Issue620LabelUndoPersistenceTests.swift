import Foundation
import PurePTCore
import Testing

@testable import PurePT

@MainActor
@Suite("Issue #620 label undo persistence failure handling")
struct Issue620LabelUndoPersistenceTests {
  private static let hashA = "0123456789abcdef0123456789abcdef01234567"

  private static func torrentJSON(id: Int, hash: String, labels: [String]) -> String {
    let encodedLabels = labels.map { "\"\($0)\"" }.joined(separator: ",")
    return """
      {
        "id": \(id),
        "hashString": "\(hash)",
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
        "labels": [\(encodedLabels)]
      }
      """
  }

  private static func makeOriginalRecord(for profile: ServerProfile) -> BatchOperationRecord {
    BatchOperationRecord(
      createdAt: Date(),
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(hashA),
          status: .confirmed,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["movies"], target: ["movies", "pt"])
        )
      ]
    )
  }

  @Test("Failing undo outcome write keeps unknown state and error visible")
  func failFirstUndoOutcomeWriteKeepsUnknownVisible() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue620-fail-first")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let initialJSON = Self.torrentJSON(id: 1, hash: Self.hashA, labels: ["movies", "pt"])
      let transport = Issue620MockTransport(torrentsJSON: "[\(initialJSON)]")
      let store = Issue620FailNthUpdateStore(failOnUpdateNumber: 1)
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let originalRecord = Self.makeOriginalRecord(for: profile)
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      transport.resetCalls()

      let result = await appState.applyLabelUndo(preview: preview)

      #expect(!result)
      #expect(appState.actionNotice?.style == .warning)
      #expect(appState.batchHistoryLastError != nil)
      #expect(store.updatedRecordIDs.count == 1)
      #expect(transport.setCallCount == 1)

      let undoInMemory = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      #expect(undoInMemory?.items.first?.status == .unknown)
      #expect(undoInMemory?.items.first?.failureCategory == .loggingFailed)
      #expect(store.updatedRecordIDs.first == undoInMemory?.id)

      let originalInMemory = appState.batchOperationRecords.first { $0.id == originalRecord.id }
      #expect(originalInMemory?.items.first?.isUndone == false)

      appState.reloadBatchOperationHistory()
      let undoReloaded = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      let originalReloaded = appState.batchOperationRecords.first { $0.id == originalRecord.id }
      #expect(undoReloaded?.items.first?.status == .requested)
      #expect(originalReloaded?.items.first?.isUndone == false)
      #expect(transport.setCallCount == 1)
    }
  }

  @Test("Failing original-record undone write warns and omits durable undone marker")
  func failSecondUndoOutcomeWriteOmitsUndoneMarker() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue620-fail-second")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let initialJSON = Self.torrentJSON(id: 1, hash: Self.hashA, labels: ["movies", "pt"])
      let transport = Issue620MockTransport(torrentsJSON: "[\(initialJSON)]")
      let store = Issue620FailNthUpdateStore(failOnUpdateNumber: 2)
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let originalRecord = Self.makeOriginalRecord(for: profile)
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      transport.resetCalls()

      let result = await appState.applyLabelUndo(preview: preview)

      #expect(!result)
      #expect(appState.actionNotice?.style == .warning)
      #expect(appState.batchHistoryLastError != nil)
      #expect(store.updatedRecordIDs.count == 2)
      #expect(transport.setCallCount == 1)

      let undoInMemory = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      #expect(undoInMemory?.items.first?.status == .confirmed)

      let originalInMemory = appState.batchOperationRecords.first { $0.id == originalRecord.id }
      #expect(originalInMemory?.items.first?.status == .confirmed)
      #expect(originalInMemory?.items.first?.failureCategory == nil)
      #expect(originalInMemory?.items.first?.isUndone == false)
      #expect(originalInMemory?.needsReconciliation == false)
      #expect(
        appState.actionNotice?.message.contains("Could not persist operation history") == true)

      appState.reloadBatchOperationHistory()
      let undoReloaded = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      let originalReloaded = appState.batchOperationRecords.first { $0.id == originalRecord.id }
      #expect(undoReloaded?.items.first?.status == .confirmed)
      #expect(originalReloaded?.items.first?.status == .confirmed)
      #expect(originalReloaded?.items.first?.isUndone == false)
      #expect(originalReloaded?.needsReconciliation == false)
      #expect(transport.setCallCount == 1)
    }
  }

  @Test("Persistence failure after mid-undo epoch change keeps warning notice")
  func failUndoOutcomeWriteAcrossProfileSwitchKeepsWarningNotice() async throws {
    try await L10n.withLanguageMode(.english) {
      let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue620-epoch-change")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

      let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
      let otherProfile = ServerProfile(name: "Other", host: "127.0.0.2", port: 9091)
      let initialJSON = Self.torrentJSON(id: 1, hash: Self.hashA, labels: ["movies", "pt"])
      let transport = Issue620MockTransport(torrentsJSON: "[\(initialJSON)]")
      let store = Issue620FailNthUpdateStore(failOnUpdateNumber: 1)
      let appState = AppState(
        profiles: [profile, otherProfile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        batchOperationLogStore: store
      )
      await appState.refresh(forceSessionFetch: true)

      let originalRecord = Self.makeOriginalRecord(for: profile)
      try store.recordIntent(originalRecord, now: Date())
      appState.reloadBatchOperationHistory()

      guard let preview = appState.prepareLabelUndoPreview(for: originalRecord.id) else {
        Issue.record("Expected label undo preview")
        return
      }
      transport.resetCalls()
      transport.setOnSet { [weak appState] in
        appState?.selectProfile(otherProfile.id)
      }

      let result = await appState.applyLabelUndo(preview: preview)

      #expect(!result)
      #expect(appState.actionNotice?.style == .warning)
      #expect(appState.batchHistoryLastError != nil)
      #expect(transport.setCallCount == 1)
      let undoInMemory = appState.batchOperationRecords.first {
        $0.isUndoRecord && $0.undoneFromRecordID == originalRecord.id
      }
      #expect(undoInMemory?.items.first?.status == .unknown)
      #expect(undoInMemory?.items.first?.failureCategory == .loggingFailed)
    }
  }

  @Test("updateBatchItems returns persistence status")
  func updateBatchItemsReturnsPersistenceStatus() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue620-update-return")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let store = Issue620FailNthUpdateStore(failOnUpdateNumber: 2)
    let appState = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: Issue620MockTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: store
    )
    let record = Self.makeOriginalRecord(for: profile)
    try store.recordIntent(record, now: Date())
    appState.reloadBatchOperationHistory()

    guard let itemID = record.items.first?.id else {
      Issue.record("Expected record item")
      return
    }
    let emptyResult = appState.updateBatchItems(recordID: record.id, updates: [:])
    #expect(emptyResult)

    let firstResult = appState.updateBatchItems(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .confirmed)]
    )
    #expect(firstResult)

    let secondResult = appState.updateBatchItems(
      recordID: record.id,
      updates: [itemID: BatchOperationItemUpdate(status: .confirmed, isUndone: true)]
    )
    #expect(!secondResult)
    #expect(appState.batchHistoryLastError != nil)
  }
}

private final class Issue620MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsArrayJSON: [[String: Any]]
  private var recordedSetCalls = 0
  private var onSet: (@MainActor @Sendable () -> Void)?

  init(torrentsJSON: String = "[]") {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArrayJSON =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var setCallCount: Int {
    lock.withLock { recordedSetCalls }
  }

  func resetCalls() {
    lock.withLock { recordedSetCalls = 0 }
  }

  func setOnSet(_ handler: (@MainActor @Sendable () -> Void)?) {
    lock.withLock { onSet = handler }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let responseBody: [String: Any]
    switch method {
    case "session-get":
      responseBody = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "rpc-version-minimum": 14,
          "version": "4.0.6",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "download-dir": "/downloads",
        ],
      ]
    case "torrent-get":
      let torrents = lock.withLock { torrentsArrayJSON }
      responseBody = ["result": "success", "arguments": ["torrents": torrents]]
    case "torrent-set":
      let hook = lock.withLock { () -> (@MainActor @Sendable () -> Void)? in
        recordedSetCalls += 1
        if let labels = arguments["labels"] as? [String],
          let ids = arguments["ids"] as? [Int]
        {
          let idSet = Set(ids)
          for index in torrentsArrayJSON.indices {
            if let torrentID = torrentsArrayJSON[index]["id"] as? Int,
              idSet.contains(torrentID)
            {
              torrentsArrayJSON[index]["labels"] = labels
            }
          }
        }
        return onSet
      }
      if let hook {
        await hook()
      }
      responseBody = ["result": "success", "arguments": [String: Any]()]
    default:
      responseBody = ["result": "success", "arguments": [String: Any]()]
    }

    let data = try JSONSerialization.data(withJSONObject: responseBody)
    let url = request.url ?? URL(fileURLWithPath: "/")
    let response = HTTPURLResponse(
      url: url,
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    )
    guard let response else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

private final class Issue620FailNthUpdateStore: BatchOperationLogStoring, @unchecked Sendable {
  private let inner = InMemoryBatchOperationLogStore()
  private let lock = NSLock()
  private let failOnUpdateNumber: Int
  private var updateCount = 0
  private var recordedRecordIDs: [UUID] = []

  init(failOnUpdateNumber: Int) {
    self.failOnUpdateNumber = failOnUpdateNumber
  }

  var updatedRecordIDs: [UUID] {
    lock.withLock { recordedRecordIDs }
  }

  func loadAll() -> [BatchOperationRecord] { inner.loadAll() }
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy { inner.loadRetentionPolicy() }

  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try inner.updateRetentionPolicy(policy, now: now)
  }

  func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    try inner.recordIntent(record, now: now)
  }

  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    let shouldFail = lock.withLock { () -> Bool in
      updateCount += 1
      recordedRecordIDs.append(recordID)
      return updateCount == failOnUpdateNumber
    }
    if shouldFail {
      throw BatchOperationLogError.writeFailed("Simulated outcome write failure")
    }
    try inner.updateItemStatuses(recordID: recordID, updates: updates, now: now)
  }

  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try inner.replaceRecord(record, now: now)
  }

  func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try inner.markRestartPendingAsUnknown(now: now)
  }

  func clearAll() throws { try inner.clearAll() }
  func clear(olderThan cutoff: Date) throws { try inner.clear(olderThan: cutoff) }
  func pruneExpired(now: Date) throws { try inner.pruneExpired(now: now) }
}
