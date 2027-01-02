import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue673MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var torrentsArrayJSON: [[String: Any]]
  private var removedIDBatches: [[String]] = []
  private var onGetTorrents: (@Sendable () -> Void)?

  init(torrentsJSON: String) {
    let data = Data(torrentsJSON.utf8)
    self.torrentsArrayJSON =
      (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var removeCalls: [[String]] {
    lock.withLock { removedIDBatches }
  }

  func setTorrentsJSON(_ json: String) {
    lock.withLock {
      torrentsArrayJSON =
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }
  }

  func setOnGetTorrents(_ hook: (@Sendable () -> Void)?) {
    lock.withLock { onGetTorrents = hook }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let responseObject: [String: Any]
    switch method {
    case "session-get":
      responseObject = [
        "result": "success",
        "arguments": [
          "rpc-version": 17,
          "version": "4.0.5",
          "download-dir": "/downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "torrent-get":
      let hook = lock.withLock { onGetTorrents }
      hook?()
      let torrents = lock.withLock { torrentsArrayJSON }
      responseObject = [
        "result": "success",
        "arguments": ["torrents": torrents],
      ]
    case "torrent-remove":
      let rawIDs = arguments["ids"] as? [Any] ?? []
      let stringIDs = rawIDs.map { "\($0)" }
      lock.withLock { removedIDBatches.append(stringIDs) }
      responseObject = [
        "result": "success",
        "arguments": [String: Any](),
      ]
    default:
      responseObject = [
        "result": "success",
        "arguments": [String: Any](),
      ]
    }

    let data = try JSONSerialization.data(withJSONObject: responseObject)
    let url = request.url ?? URL(string: "http://127.0.0.1:9091/transmission/rpc")
    let response = HTTPURLResponse(
      url: try #require(url),
      statusCode: 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )
    return (data, try #require(response))
  }
}

@Suite("Issue 673 Tracker Cleanup Confirmed Selection")
@MainActor
struct Issue673TrackerCleanupSelectionTests {
  private static let hashA = String(format: "%040x", 0x673A)
  private static let hashB = String(format: "%040x", 0x673B)

  private static func torrentJSON(
    id: Int,
    hash: String,
    name: String,
    uploadRatio: Double,
    secondsSeeding: Int64,
    host: String = "tracker.example.org",
    result: String = "Unregistered torrent"
  ) -> String {
    let uploaded = Int64(Double(2_048) * uploadRatio)
    return """
      {
        "id": \(id),
        "hashString": "\(hash)",
        "name": "\(name)",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 2048,
        "sizeWhenDone": 2048,
        "leftUntilDone": 0,
        "haveValid": 2048,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": \(uploadRatio),
        "uploadedEver": \(uploaded),
        "downloadedEver": 2048,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1700000000,
        "doneDate": 1700000100,
        "activityDate": 1700000200,
        "secondsSeeding": \(secondsSeeding),
        "isPrivate": true,
        "trackerStats": [
          {
            "id": 0,
            "announce": "https://\(host)/announce",
            "host": "\(host)",
            "lastAnnounceSucceeded": false,
            "lastAnnounceResult": "\(result)",
            "lastAnnounceTime": 1700000000,
            "hasAnnounced": true
          }
        ],
        "files": [
          {
            "name": "\(name)/file.bin",
            "length": 2048,
            "bytesCompleted": 2048
          }
        ]
      }
      """
  }

  private static func makeState(
    transport: Issue673MockTransport,
    defaults: UserDefaults
  ) -> AppState {
    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    return state
  }

  @Test("Skipped H&R task becoming eligible during refresh is never removed")
  func skippedHitAndRunTaskBecomingEligibleStaysSkipped() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue673-hr-upgrade")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // A has met the default PT rule (ratio >= 1.0); B is still H&R protected.
    let initialA = Self.torrentJSON(
      id: 1,
      hash: Self.hashA,
      name: "Eligible Task A",
      uploadRatio: 1.5,
      secondsSeeding: 86_400 * 10
    )
    let initialB = Self.torrentJSON(
      id: 2,
      hash: Self.hashB,
      name: "Protected Task B",
      uploadRatio: 0.2,
      secondsSeeding: 60
    )
    let transport = Issue673MockTransport(torrentsJSON: "[\(initialA),\(initialB)]")
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true)
    #expect(state.torrents.count == 2)

    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)

    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.items.count == 2)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    let itemB = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashB) })
    #expect(itemA.canRemoveTaskOnly)
    #expect(itemB.skipReason == .hitAndRunProtected)

    // Before the forced refresh completes, B meets its H&R threshold.
    let unprotectedB = Self.torrentJSON(
      id: 2,
      hash: Self.hashB,
      name: "Protected Task B",
      uploadRatio: 1.5,
      secondsSeeding: 86_400 * 10
    )
    transport.setOnGetTorrents {
      transport.setTorrentsJSON("[\(initialA),\(unprotectedB)]")
    }

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      retainedTaskIDs: [],
      confirmedTaskIDs: [itemA.id]
    )

    let removeCalls = transport.removeCalls
    #expect(removeCalls.count == 1)
    #expect(removeCalls.first == ["1"])

    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    let outcomeB = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashB) })
    #expect(outcomeA.status == .confirmed)
    #expect(outcomeB.status == .skipped)
    #expect(outcomeB.skipReason == .hitAndRunProtected)
  }

  @Test("Superset confirmedTaskIDs cannot add a skipped preview item")
  func supersetConfirmedIDsCannotAddSkippedItem() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue673-superset")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let initialA = Self.torrentJSON(
      id: 1,
      hash: Self.hashA,
      name: "Eligible Task A",
      uploadRatio: 1.5,
      secondsSeeding: 86_400 * 10
    )
    let initialB = Self.torrentJSON(
      id: 2,
      hash: Self.hashB,
      name: "Protected Task B",
      uploadRatio: 0.2,
      secondsSeeding: 60
    )
    let transport = Issue673MockTransport(torrentsJSON: "[\(initialA),\(initialB)]")
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    let itemB = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashB) })

    let unprotectedB = Self.torrentJSON(
      id: 2,
      hash: Self.hashB,
      name: "Protected Task B",
      uploadRatio: 1.5,
      secondsSeeding: 86_400 * 10
    )
    transport.setOnGetTorrents {
      transport.setTorrentsJSON("[\(initialA),\(unprotectedB)]")
    }

    // Even if a caller passes both A and B (or omits confirmedTaskIDs), B stays skipped.
    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      retainedTaskIDs: [],
      confirmedTaskIDs: [itemA.id, itemB.id]
    )

    #expect(transport.removeCalls == [["1"]])
    #expect(result.confirmedCount == 1)
    #expect(result.skippedCount == 1)
    let outcomeB = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashB) })
    #expect(outcomeB.status == .skipped)
    #expect(outcomeB.skipReason == .hitAndRunProtected)
  }

  @Test("Explicit empty confirmedTaskIDs skips eligible tasks without calling remove")
  func emptyConfirmedIDsSkipsAllTasks() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue673-empty-confirm")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let initialA = Self.torrentJSON(
      id: 1,
      hash: Self.hashA,
      name: "Eligible Task A",
      uploadRatio: 1.5,
      secondsSeeding: 86_400 * 10
    )
    let transport = Issue673MockTransport(torrentsJSON: "[\(initialA)]")
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: snapshot.groups[0])
    #expect(preview.eligibleCount == 1)

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      retainedTaskIDs: [],
      confirmedTaskIDs: []
    )

    #expect(transport.removeCalls.isEmpty)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeA.skipReason == .userRetained)
  }
}
