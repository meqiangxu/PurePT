import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue629TransmissionMock: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsArray: [[String: Any]]

  init(torrentsJSON: String) {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArray =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsArray =
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let torrents = lock.withLock { torrentsArray }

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
        "arguments": ["torrents": torrents],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

@MainActor
@Suite("Issue #629 AppState Label Evidence Reconciliation")
struct Issue629MissingLabelEvidenceAppTests {
  private static let hashA = "2222222222222222222222222222222222222222"

  private static func torrentJSON(labelsField: String?) -> String {
    let labelsPart = labelsField.map { ",\"labels\":\($0)" } ?? ""
    return """
      {"id":1,"hashString":"\(hashA)","name":"Alpha","status":6\(labelsPart)}
      """
  }

  private static func makeLabelRecord(
    profile: ServerProfile,
    createdAt: Date,
    prior: [String],
    target: [String]
  ) -> BatchOperationRecord {
    BatchOperationRecord(
      createdAt: createdAt,
      updatedAt: createdAt,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(hashA),
          status: .unknown,
          failureCategory: .timeout,
          labelDelta: BatchLabelDelta.makeSafe(prior: prior, target: target),
          updatedAt: createdAt
        )
      ]
    )
  }

  @Test("Cached and live reconcile leave unknown label records untouched when labels are omitted")
  func omittedLabelsLeaveRecordUnknownOnCachedAndLivePaths() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue629-omitted")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Seedbox", host: "127.0.0.1", port: 9091)
      let transport = Issue629TransmissionMock(
        torrentsJSON: "[\(Self.torrentJSON(labelsField: nil))]"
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

      let createdAt = Date().addingTimeInterval(-60)
      let clearRecord = Self.makeLabelRecord(
        profile: profile,
        createdAt: createdAt,
        prior: ["pt"],
        target: []
      )
      let addRecord = Self.makeLabelRecord(
        profile: profile,
        createdAt: createdAt,
        prior: [],
        target: ["pt"]
      )
      try store.recordIntent(clearRecord, now: createdAt)
      try store.recordIntent(addRecord, now: createdAt)

      // Complete a full sync whose payload omits the labels field.
      await appState.refresh(forceSessionFetch: true)
      await appState.portTestTask?.value
      appState.reloadBatchOperationHistory()

      // Cached path must leave both records unknown rather than confirming clear or failing add.
      let cachedClear = try #require(appState.reconcileBatchRecord(clearRecord.id))
      #expect(!cachedClear.hasChanges)
      #expect(cachedClear.itemResults.first?.outcome == .unavailable)
      #expect(cachedClear.updatedRecord.items.first?.status == .unknown)
      #expect(cachedClear.updatedRecord.items.first?.reconciledAt == nil)

      let cachedAdd = try #require(appState.reconcileBatchRecord(addRecord.id))
      #expect(!cachedAdd.hasChanges)
      #expect(cachedAdd.itemResults.first?.outcome == .unavailable)
      #expect(cachedAdd.updatedRecord.items.first?.status == .unknown)
      #expect(cachedAdd.updatedRecord.items.first?.reconciledAt == nil)

      // Live path must also reject missing labels evidence and keep the record unknown.
      let liveClear = try #require(await appState.reconcileBatchRecordLive(clearRecord.id))
      #expect(!liveClear.hasChanges)
      #expect(liveClear.itemResults.first?.outcome == .unavailable)
      #expect(liveClear.updatedRecord.items.first?.status == .unknown)
      #expect(
        appState.batchHistoryReconciliationNotice?.message
          == "Server did not return tag data needed to verify this label change."
      )
    }
  }

  @Test("Cached and live reconcile confirm clear when explicit empty labels array is returned")
  func explicitEmptyLabelsConfirmClearOnCachedAndLivePaths() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue629-empty")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    try await L10n.withLanguageMode(.english) {
      let profile = ServerProfile(name: "Seedbox", host: "127.0.0.1", port: 9091)
      let transport = Issue629TransmissionMock(
        torrentsJSON: "[\(Self.torrentJSON(labelsField: "[]"))]"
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

      let createdAt = Date().addingTimeInterval(-60)
      let cachedClearRecord = Self.makeLabelRecord(
        profile: profile,
        createdAt: createdAt,
        prior: ["pt"],
        target: []
      )
      let liveClearRecord = Self.makeLabelRecord(
        profile: profile,
        createdAt: createdAt,
        prior: ["movies"],
        target: []
      )
      try store.recordIntent(cachedClearRecord, now: createdAt)
      try store.recordIntent(liveClearRecord, now: createdAt)

      await appState.refresh(forceSessionFetch: true)
      await appState.portTestTask?.value
      appState.reloadBatchOperationHistory()

      let cachedReport = try #require(appState.reconcileBatchRecord(cachedClearRecord.id))
      #expect(cachedReport.hasChanges)
      #expect(cachedReport.itemResults.first?.outcome == .confirmedByLiveState)
      #expect(cachedReport.updatedRecord.items.first?.status == .confirmed)

      let liveReport = try #require(await appState.reconcileBatchRecordLive(liveClearRecord.id))
      #expect(liveReport.hasChanges)
      #expect(liveReport.itemResults.first?.outcome == .confirmedByLiveState)
      #expect(liveReport.updatedRecord.items.first?.status == .confirmed)
    }
  }
}
