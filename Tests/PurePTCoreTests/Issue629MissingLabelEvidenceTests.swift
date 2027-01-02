import Foundation
import Testing

@testable import PurePTCore

@Suite("Issue #629 Missing Label Evidence Reconciliation")
struct Issue629MissingLabelEvidenceTests {
  private static let hashA = "1111111111111111111111111111111111111111"

  private static func makeProfile() -> ServerProfile {
    ServerProfile(name: "Seedbox", host: "127.0.0.1", port: 9091, engine: .transmission)
  }

  private static func decodeTorrent(json: String) throws -> Torrent {
    try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
  }

  private static func makeLabelRecord(
    profile: ServerProfile,
    createdAt: Date,
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory? = .timeout,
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
          status: status,
          failureCategory: failureCategory,
          labelDelta: BatchLabelDelta.makeSafe(prior: prior, target: target),
          updatedAt: createdAt
        )
      ]
    )
  }

  @Test("Missing labels field does not confirm clearing the last label")
  func missingLabelsFieldDoesNotConfirmClear() throws {
    let profile = Self.makeProfile()
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    let later = createdAt.addingTimeInterval(30)
    let torrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6}
        """
    )
    #expect(!torrent.hasLabelsEvidence)
    #expect(torrent.labels.isEmpty)

    let record = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .unknown,
      prior: ["pt"],
      target: []
    )

    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): torrent],
      inventoryCapturedAt: later,
      now: later
    )

    #expect(!report.hasChanges)
    #expect(report.itemResults.first?.outcome == .unavailable)
    #expect(report.itemResults.first?.proposedStatus == .unknown)
    #expect(report.updatedRecord.items.first?.status == .unknown)
    #expect(report.updatedRecord.items.first?.failureCategory == .timeout)
    #expect(report.updatedRecord.items.first?.reconciledAt == nil)
  }

  @Test("Missing labels field does not mark add-from-empty as failed")
  func missingLabelsFieldDoesNotFailAddFromEmpty() throws {
    let profile = Self.makeProfile()
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    let later = createdAt.addingTimeInterval(30)
    let torrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6}
        """
    )
    #expect(!torrent.hasLabelsEvidence)

    let record = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .unknown,
      prior: [],
      target: ["pt"]
    )

    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): torrent],
      inventoryCapturedAt: later,
      now: later
    )

    #expect(!report.hasChanges)
    #expect(report.itemResults.first?.outcome == .unavailable)
    #expect(report.itemResults.first?.proposedStatus == .unknown)
    #expect(report.updatedRecord.items.first?.status == .unknown)
    #expect(report.updatedRecord.items.first?.failureCategory == .timeout)
    #expect(report.updatedRecord.items.first?.reconciledAt == nil)
  }

  @Test("Missing labels field preserves requested status and failure category")
  func missingLabelsFieldPreservesRequestedStatus() throws {
    let profile = Self.makeProfile()
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    let later = createdAt.addingTimeInterval(30)
    let torrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6}
        """
    )
    #expect(!torrent.hasLabelsEvidence)

    let record = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .requested,
      failureCategory: nil,
      prior: ["pt"],
      target: []
    )

    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): torrent],
      inventoryCapturedAt: later,
      now: later
    )

    #expect(!report.hasChanges)
    #expect(report.itemResults.first?.outcome == .unavailable)
    #expect(report.itemResults.first?.proposedStatus == .requested)
    #expect(report.updatedRecord.items.first?.status == .requested)
    #expect(report.updatedRecord.items.first?.failureCategory == nil)
    #expect(report.updatedRecord.items.first?.reconciledAt == nil)
  }

  @Test("Explicit empty labels array confirms clear and fails unapplied add")
  func explicitEmptyLabelsArrayReconciles() throws {
    let profile = Self.makeProfile()
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    let later = createdAt.addingTimeInterval(30)
    let torrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6,"labels":[]}
        """
    )
    #expect(torrent.hasLabelsEvidence)
    #expect(torrent.labels.isEmpty)

    let clearRecord = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .unknown,
      prior: ["pt"],
      target: []
    )
    let clearReport = BatchOperationReconciler.reconcile(
      record: clearRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): torrent],
      inventoryCapturedAt: later,
      now: later
    )
    #expect(clearReport.hasChanges)
    #expect(clearReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(clearReport.updatedRecord.items.first?.status == .confirmed)
    #expect(clearReport.updatedRecord.items.first?.reconciledAt == later)

    let addRecord = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .unknown,
      prior: [],
      target: ["pt"]
    )
    let addReport = BatchOperationReconciler.reconcile(
      record: addRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): torrent],
      inventoryCapturedAt: later,
      now: later
    )
    #expect(addReport.hasChanges)
    #expect(addReport.itemResults.first?.outcome == .notApplied)
    #expect(addReport.updatedRecord.items.first?.status == .failed)
    #expect(addReport.updatedRecord.items.first?.reconciledAt == later)
  }

  @Test("buildLabelUndoPreview blocks missing labels evidence and allows explicit empty labels")
  func labelUndoPreviewDistinguishesMissingLabelsFromEmptyArray() throws {
    let profile = Self.makeProfile()
    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)

    let missingTorrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6}
        """
    )
    let explicitEmptyTorrent = try Self.decodeTorrent(
      json: """
        {"id":1,"hashString":"\(Self.hashA)","name":"Alpha","status":6,"labels":[]}
        """
    )

    let clearRecord = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .confirmed,
      failureCategory: nil,
      prior: ["pt"],
      target: []
    )
    let addRecord = Self.makeLabelRecord(
      profile: profile,
      createdAt: createdAt,
      status: .confirmed,
      failureCategory: nil,
      prior: [],
      target: ["pt"]
    )

    let missingClearPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: clearRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): missingTorrent]
    )
    #expect(missingClearPreview.eligibleItems.isEmpty)
    #expect(missingClearPreview.items.first?.blockReason == .inventoryUnavailable)
    #expect(missingClearPreview.items.first?.currentLabels == [])

    let missingAddPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: addRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): missingTorrent]
    )
    #expect(missingAddPreview.eligibleItems.isEmpty)
    #expect(missingAddPreview.items.first?.blockReason == .inventoryUnavailable)

    let explicitClearPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: clearRecord,
      liveProfile: profile,
      liveTorrentsByID: [TorrentID(Self.hashA): explicitEmptyTorrent]
    )
    #expect(explicitClearPreview.eligibleItems.count == 1)
    #expect(explicitClearPreview.items.first?.blockReason == nil)
    #expect(explicitClearPreview.items.first?.currentLabels == [])
  }

  @Test("qBittorrent sync/maindata preserves missing tags distinct from empty tags")
  func qBittorrentMainDataTracksTagsEvidence() async throws {
    let hashMissing = String(repeating: "a", count: 40)
    let hashEmpty = String(repeating: "b", count: 40)
    let payload = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(hashMissing)": {
            "name": "Missing", "state": "stalledUP", "progress": 1
          },
          "\(hashEmpty)": {
            "name": "Empty", "tags": "", "state": "stalledUP", "progress": 1
          }
        }
      }
      """
    let transport = Issue629QBitTransport(mainDataJSON: payload)
    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let delta = try await backend.getTorrentDelta(target: .all)

    let missing = try #require(delta.torrents.first { $0.id == TorrentID(hashMissing) })
    let empty = try #require(delta.torrents.first { $0.id == TorrentID(hashEmpty) })
    #expect(!missing.hasLabelsEvidence)
    #expect(missing.labels.isEmpty)
    #expect(empty.hasLabelsEvidence)
    #expect(empty.labels.isEmpty)

    let createdAt = Date(timeIntervalSince1970: 1_750_000_000)
    let later = createdAt.addingTimeInterval(30)
    let missingRecord = BatchOperationRecord(
      createdAt: createdAt,
      updatedAt: createdAt,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(hashMissing),
          status: .unknown,
          failureCategory: .timeout,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["pt"], target: []),
          updatedAt: createdAt
        )
      ]
    )
    let emptyRecord = BatchOperationRecord(
      createdAt: createdAt,
      updatedAt: createdAt,
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .labelChange,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(hashEmpty),
          status: .unknown,
          failureCategory: .timeout,
          labelDelta: BatchLabelDelta.makeSafe(prior: ["pt"], target: []),
          updatedAt: createdAt
        )
      ]
    )
    let byID = Dictionary(uniqueKeysWithValues: delta.torrents.map { ($0.id, $0) })

    let missingReport = BatchOperationReconciler.reconcile(
      record: missingRecord,
      liveProfile: profile,
      liveTorrentsByID: byID,
      inventoryCapturedAt: later,
      now: later
    )
    #expect(!missingReport.hasChanges)
    #expect(missingReport.itemResults.first?.outcome == .unavailable)
    #expect(missingReport.updatedRecord.items.first?.status == .unknown)

    let emptyReport = BatchOperationReconciler.reconcile(
      record: emptyRecord,
      liveProfile: profile,
      liveTorrentsByID: byID,
      inventoryCapturedAt: later,
      now: later
    )
    #expect(emptyReport.hasChanges)
    #expect(emptyReport.itemResults.first?.outcome == .confirmedByLiveState)
    #expect(emptyReport.updatedRecord.items.first?.status == .confirmed)
  }
}

private final class Issue629QBitTransport: RPCTransport, @unchecked Sendable {
  private let mainDataJSON: String

  init(mainDataJSON: String) {
    self.mainDataJSON = mainDataJSON
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    let headers: [String: String]?
    let body: Data
    if path.hasSuffix("/auth/login") {
      headers = ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      body = Data("Ok.".utf8)
    } else if path.hasSuffix("/sync/maindata") {
      headers = nil
      body = Data(mainDataJSON.utf8)
    } else if path.hasSuffix("/app/webapiVersion") {
      headers = nil
      body = Data("2.9.3".utf8)
    } else {
      headers = nil
      body = Data("[]".utf8)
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
    return (body, response)
  }
}
