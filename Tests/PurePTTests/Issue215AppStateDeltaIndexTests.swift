import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class DeltaIndexMockTransport: RPCTransport, @unchecked Sendable {
  struct ResponsePayload: Sendable {
    var torrentsJSON: String
    var fullTorrentsJSON: String?
    var removedJSON: String = "[]"
    var torrentCount: Int
    var sessionID: String = "sess-215"
  }

  private let lock = NSLock()
  private var payload: ResponsePayload
  private var fullTorrentGetCalls = 0

  init(initial: ResponsePayload) {
    self.payload = initial
  }

  func setPayload(_ next: ResponsePayload) {
    lock.withLock {
      payload = next
    }
  }

  func resetCallCounts() {
    lock.withLock {
      fullTorrentGetCalls = 0
    }
  }

  var fullSyncCallCount: Int {
    lock.withLock { fullTorrentGetCalls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let body = request.httpBody else {
      throw URLError(.badURL)
    }
    let jsonObject = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let method = jsonObject?["method"] as? String ?? ""
    let snapshot = lock.withLock { payload }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {"result":"success","arguments":{
          "version":"4.0.6",
          "dht-enabled":false,
          "pex-enabled":false,
          "lpd-enabled":false,
          "download-dir":"/downloads"
        }}
        """
    case "session-stats":
      responseJSON = """
        {"result":"success","arguments":{
          "activeTorrentCount":\(snapshot.torrentCount),
          "downloadSpeed":0,
          "pausedTorrentCount":0,
          "torrentCount":\(snapshot.torrentCount),
          "uploadSpeed":0
        }}
        """
    case "torrent-get":
      let args = jsonObject?["arguments"] as? [String: Any]
      let torrentsBody: String
      if args?["ids"] == nil {
        lock.withLock {
          fullTorrentGetCalls += 1
        }
        torrentsBody = snapshot.fullTorrentsJSON ?? snapshot.torrentsJSON
      } else {
        torrentsBody = snapshot.torrentsJSON
      }
      responseJSON = """
        {"result":"success","arguments":{
          "torrents":\(torrentsBody),
          "removed":\(snapshot.removedJSON)
        }}
        """
    case "torrent-stop":
      responseJSON = #"{"result":"success","arguments":{}}"#
    default:
      responseJSON = #"{"result":"success","arguments":{}}"#
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": snapshot.sessionID]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(responseJSON.utf8), response)
  }
}

@Suite("Issue #215 AppState Delta Identity Index Lifecycle")
@MainActor
struct Issue215AppStateDeltaIndexTests {
  private static func torrentJSON(
    id: Int,
    hashString: String,
    name: String,
    rateUpload: Int = 0
  ) -> String {
    """
    {
      "id": \(id),
      "hashString": "\(hashString)",
      "name": "\(name)",
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": \(rateUpload),
      "uploadRatio": 1.0,
      "uploadedEver": 1024,
      "downloadedEver": 1024,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1700000000
    }
    """
  }

  private static func makeState(
    transport: DeltaIndexMockTransport,
    scope: String
  ) throws -> (AppState, UserDefaults, String) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    return (state, defaults, suiteName)
  }

  @Test("AppState rebinds in-place updates and rebuilds after structural deltas")
  func appStateDeltaIndexLifecycle() async throws {
    let hash1 = String(repeating: "a", count: 40)
    let hash2 = String(repeating: "b", count: 40)
    let hash3 = String(repeating: "c", count: 40)

    let t1 = Self.torrentJSON(id: 1, hashString: hash1, name: "Alpha")
    let t2 = Self.torrentJSON(id: 2, hashString: hash2, name: "Beta")
    let transport = DeltaIndexMockTransport(
      initial: .init(torrentsJSON: "[\(t1),\(t2)]", torrentCount: 2)
    )
    let (state, defaults, suiteName) = try Self.makeState(
      transport: transport,
      scope: "issue215-lifecycle"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    // 1. Full sync builds an unambiguous index bound to state.torrents.
    await state.refresh(forceSessionFetch: true)
    #expect(state.torrents.count == 2)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 2. Unchanged sparse delta keeps the exact same validated index and torrent array.
    transport.setPayload(.init(torrentsJSON: "[\(t2)]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.count == 2)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 3. Same-transmissionID in-place update rebinds the index to the new array.
    let t2Fast = Self.torrentJSON(id: 2, hashString: hash2, name: "Beta", rateUpload: 4096)
    transport.setPayload(.init(torrentsJSON: "[\(t2Fast)]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.first(where: { $0.id == TorrentID(hash2) })?.rateUpload == 4096)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 4. Subsequent unchanged delta remains valid on the rebound index.
    transport.setPayload(.init(torrentsJSON: "[\(t2Fast)]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 5. Adding a new torrent replaces the old index before the next sparse poll.
    let beforeAdd = state.torrentDeltaIdentityIndex
    let t3 = Self.torrentJSON(id: 3, hashString: hash3, name: "Gamma")
    transport.setPayload(.init(torrentsJSON: "[\(t3)]", torrentCount: 3))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.count == 3)
    #expect(beforeAdd?.matches(state.torrents) == false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    transport.setPayload(.init(torrentsJSON: "[\(t1),\(t2Fast),\(t3)]", torrentCount: 3))
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    transport.setPayload(.init(torrentsJSON: "[\(t3)]", torrentCount: 3))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 6. Full sync with a removal also rebuilds the index.
    transport.setPayload(.init(torrentsJSON: "[\(t1),\(t2Fast)]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.torrents.count == 2)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 7. Same-tick remove + re-add with a new transmissionID replaces the index.
    let beforeReadd = state.torrentDeltaIdentityIndex
    let t1Readded = Self.torrentJSON(id: 10, hashString: hash1, name: "Alpha Readded")
    transport.setPayload(.init(torrentsJSON: "[\(t1Readded)]", removedJSON: "[1]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.first(where: { $0.id == TorrentID(hash1) })?.transmissionID == 10)
    #expect(beforeReadd?.matches(state.torrents) == false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 8. Ambiguous duplicate-hash full sync produces isUnambiguous == false.
    let t1Dup = Self.torrentJSON(id: 11, hashString: hash1, name: "Alpha Duplicate")
    transport.setPayload(.init(torrentsJSON: "[\(t1Readded),\(t1Dup)]", torrentCount: 2))
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == false)
  }

  @Test(
    "AppState handles optimistic overlay, txID reassignment resync, 1-for-1 replace, and removal"
  )
  func appStateOptimisticOverlayAndReassignment() async throws {
    let hash1 = String(repeating: "d", count: 40)
    let hash2 = String(repeating: "e", count: 40)
    let hash3 = String(repeating: "f", count: 40)
    let t1 = Self.torrentJSON(id: 1, hashString: hash1, name: "One")
    let t2 = Self.torrentJSON(id: 2, hashString: hash2, name: "Two")
    let t3 = Self.torrentJSON(id: 3, hashString: hash3, name: "Three")

    let transport = DeltaIndexMockTransport(
      initial: .init(torrentsJSON: "[\(t1),\(t2)]", torrentCount: 2)
    )
    let (state, defaults, suiteName) = try Self.makeState(
      transport: transport,
      scope: "issue215-overlay"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    await state.refresh(forceSessionFetch: true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 1. Optimistic pause applies an overlay in place while keeping the delta index bound.
    guard let liveT1 = state.torrents.first(where: { $0.id == TorrentID(hash1) }) else {
      Issue.record("Expected live torrent 1")
      return
    }
    let t1Stopped = Self.torrentJSON(id: 1, hashString: hash1, name: "One")
      .replacingOccurrences(of: "\"status\": 6", with: "\"status\": 0")
    transport.setPayload(
      .init(
        torrentsJSON: "[\(t1Stopped)]",
        fullTorrentsJSON: "[\(t1Stopped),\(t2)]",
        torrentCount: 2
      )
    )
    await state.pauseTorrents([liveT1], bypassHitAndRunConfirmation: true)
    #expect(state.torrents.first(where: { $0.id == TorrentID(hash1) })?.status.isPaused == true)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 2. Subsequent delta returning the updated torrent keeps the index valid and matching.
    transport.setPayload(
      .init(
        torrentsJSON: "[\(t1Stopped)]",
        fullTorrentsJSON: "[\(t1Stopped),\(t2)]",
        torrentCount: 2
      )
    )
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 3. Reassigning transmissionID without removal triggers a full resync and rebuilds the index.
    transport.resetCallCounts()
    let t2Reassigned = Self.torrentJSON(id: 77, hashString: hash2, name: "Two")
    transport.setPayload(
      .init(
        torrentsJSON: "[\(t2Reassigned)]",
        fullTorrentsJSON: "[\(t1Stopped),\(t2Reassigned)]",
        torrentCount: 2
      )
    )
    await state.refresh(forceSessionFetch: false)
    #expect(transport.fullSyncCallCount >= 1)
    #expect(state.torrents.count == 2)
    #expect(state.torrentDeltaIdentityIndex?.isUnambiguous == true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 4. Same-count 1-for-1 replacement (remove id 77, add id 3) replaces the index.
    let beforeReplacement = state.torrentDeltaIdentityIndex
    transport.setPayload(
      .init(
        torrentsJSON: "[\(t3)]",
        fullTorrentsJSON: "[\(t1Stopped),\(t3)]",
        removedJSON: "[77]",
        torrentCount: 2
      )
    )
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.count == 2)
    #expect(state.torrents.contains(where: { $0.id == TorrentID(hash3) }))
    #expect(beforeReplacement?.matches(state.torrents) == false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    // 5. A normal removal after a full sync also replaces the index.
    transport.setPayload(
      .init(
        torrentsJSON: "[\(t1),\(t2)]",
        fullTorrentsJSON: "[\(t1),\(t2)]",
        torrentCount: 2
      )
    )
    await state.refresh(forceSessionFetch: false, forceFullSync: true)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)

    let beforeRemoval = state.torrentDeltaIdentityIndex
    transport.setPayload(
      .init(
        torrentsJSON: "[]",
        fullTorrentsJSON: "[\(t1)]",
        removedJSON: "[2]",
        torrentCount: 1
      )
    )
    await state.refresh(forceSessionFetch: false)
    #expect(state.torrents.count == 1)
    #expect(beforeRemoval?.matches(state.torrents) == false)
    #expect(state.torrentDeltaIdentityIndex?.matches(state.torrents) == true)
  }
}
