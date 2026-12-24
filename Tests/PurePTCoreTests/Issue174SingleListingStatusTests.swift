import Foundation
import PurePTCore
import Testing

private struct Issue174RecordedRequest: Sendable {
  let path: String
  let query: String?
  let timeout: TimeInterval
}

private final class Issue174MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Issue174RecordedRequest] = []
  private var countsByPath: [String: Int] = [:]
  private let handler: @Sendable (URLRequest, Int) throws -> (Data, URLResponse)

  init(
    handler: @escaping @Sendable (URLRequest, Int) throws -> (Data, URLResponse)
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path
    let callIndex: Int = lock.withLock {
      let next = countsByPath[path, default: 0] + 1
      countsByPath[path] = next
      recorded.append(
        Issue174RecordedRequest(
          path: path,
          query: url.query,
          timeout: request.timeoutInterval
        )
      )
      return next
    }
    return try handler(request, callIndex)
  }

  func requests() -> [Issue174RecordedRequest] {
    lock.withLock { recorded }
  }

  func count(endingWith suffix: String) -> Int {
    lock.withLock {
      recorded.filter { $0.path.hasSuffix(suffix) }.count
    }
  }
}

private func makeIssue174HTTPResponse(
  url: URL,
  statusCode: Int = 200
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
}

private func makeIssue174QBitJSONResponse(
  url: URL,
  json: String
) throws -> (Data, URLResponse) {
  (Data(json.utf8), try makeIssue174HTTPResponse(url: url))
}

private func makeIssue174Service(
  scope: String,
  profile: ServerProfile,
  backend: any TorrentBackend
) throws -> (PurePTAutomationService, UserDefaults, String) {
  let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
  let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
  try store.upsertProfile(profile, credentialUpdate: .set)
  store.setSelectedProfileID(profile.id)
  let service = PurePTAutomationService(
    store: store,
    backendFactory: { _ in backend },
    nowProvider: { Date(timeIntervalSince1970: 1_760_000_000) }
  )
  return (service, defaults, suiteName)
}

private func makeIssue174QBitProfile() -> ServerProfile {
  ServerProfile(
    name: "QBit-Status",
    host: "127.0.0.1",
    port: 8080,
    rpcPath: "/api/v2",
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

@Suite("Issue #174 Single-Listing Status Report Tests")
struct Issue174SingleListingStatusTests {
  @Test("Cold qBittorrent status uses one torrents/info listing across state changes")
  func coldQBittorrentStatusUsesSingleListingAndKeepsGlobalSpeeds() async throws {
    let hash = String(repeating: "a", count: 40)
    let transport = Issue174MockTransport { request, callIndex in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.1.0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":12345,"up_info_speed":67890,"connection_status":"connected"}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        let state = callIndex == 1 ? "pausedUP" : "uploading"
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash)",
                "name": "Debian.ISO",
                "state": "\(state)",
                "progress": 1.0,
                "size": 1000,
                "amount_left": 0,
                "dlspeed": 10,
                "upspeed": 20,
                "tracker": "https://tracker.example.org/announce",
                "trackers_count": 1
              }
            ]
            """
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{},"torrents":{}}"#
        )
      }
      return try makeIssue174QBitJSONResponse(url: url, json: "{}")
    }

    let profile = makeIssue174QBitProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue174Service(
      scope: "issue174-cold-transition",
      profile: profile,
      backend: backend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let report = try await service.getStatus()
    #expect(transport.count(endingWith: "/torrents/info") == 1)
    #expect(transport.count(endingWith: "/transfer/info") == 1)
    #expect(transport.count(endingWith: "/sync/maindata") == 0)

    #expect(report.totalTorrentCount == 1)
    #expect(report.pausedTorrentCount == 1)
    #expect(report.activeTorrentCount == 0)
    #expect(report.seedingTorrentCount == 0)
    #expect(report.activeTorrentCount + report.pausedTorrentCount == report.totalTorrentCount)
    #expect(report.downloadSpeedBytesPerSecond == 12_345)
    #expect(report.uploadSpeedBytesPerSecond == 67_890)
    #expect(report.isPTSafe)

    // Verify getStatus did not advance the sync/maindata polling cursor.
    _ = try await backend.getRecentlyActiveTorrents()
    let syncReq = try #require(
      transport.requests().first { $0.path.hasSuffix("/sync/maindata") }
    )
    #expect(syncReq.query == "rid=0")
  }

  @Test("Cold qBittorrent status with zero torrents fetches torrents/info once")
  func coldQBittorrentStatusZeroTorrents() async throws {
    let hash = String(repeating: "b", count: 40)
    let transport = Issue174MockTransport { request, callIndex in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.1.0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":512,"up_info_speed":1024,"connection_status":"connected"}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        if callIndex == 1 {
          return try makeIssue174QBitJSONResponse(url: url, json: "[]")
        }
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(hash)","name":"Late","state":"uploading","progress":1.0,"size":100}]
            """
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{},"torrents":{}}"#
        )
      }
      return try makeIssue174QBitJSONResponse(url: url, json: "{}")
    }

    let profile = makeIssue174QBitProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue174Service(
      scope: "issue174-cold-empty",
      profile: profile,
      backend: backend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let report = try await service.getStatus()
    #expect(transport.count(endingWith: "/torrents/info") == 1)
    #expect(transport.count(endingWith: "/transfer/info") == 1)
    #expect(report.totalTorrentCount == 0)
    #expect(report.activeTorrentCount == 0)
    #expect(report.seedingTorrentCount == 0)
    #expect(report.pausedTorrentCount == 0)
    #expect(report.errorTorrentCount == 0)
    #expect(report.protectedHitAndRunCount == 0)
    #expect(report.downloadSpeedBytesPerSecond == 512)
    #expect(report.uploadSpeedBytesPerSecond == 1_024)

    _ = try await backend.getRecentlyActiveTorrents()
    let syncReq = try #require(
      transport.requests().first { $0.path.hasSuffix("/sync/maindata") }
    )
    #expect(syncReq.query == "rid=0")
  }

  @Test("Cold qBittorrent status resolves tracker errors from the single listing")
  func coldQBittorrentStatusWithTrackerErrors() async throws {
    let errHash = String(repeating: "c", count: 40)
    let pausedHash = String(repeating: "d", count: 40)
    let transport = Issue174MockTransport { request, callIndex in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.1.0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":4096,"connection_status":"connected"}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        let secondState = callIndex == 1 ? "pausedUP" : "uploading"
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(errHash)",
                "name": "Err.Release",
                "state": "stalledUP",
                "progress": 1.0,
                "size": 2000,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": 0,
                "tracker": "",
                "trackers_count": 1
              },
              {
                "hash": "\(pausedHash)",
                "name": "Paused.Release",
                "state": "\(secondState)",
                "progress": 1.0,
                "size": 3000,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": 0,
                "tracker": "https://tracker.ok.org/announce",
                "trackers_count": 1
              }
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            [
              {
                "url": "https://tracker.err.org/announce?passkey=secret999",
                "status": 4,
                "tier": 0,
                "msg": "Unregistered torrent passkey=secret999"
              }
            ]
            """
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{},"torrents":{}}"#
        )
      }
      return try makeIssue174QBitJSONResponse(url: url, json: "{}")
    }

    let profile = makeIssue174QBitProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue174Service(
      scope: "issue174-cold-tracker-error",
      profile: profile,
      backend: backend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let report = try await service.getStatus()
    #expect(transport.count(endingWith: "/torrents/info") == 1)
    #expect(transport.count(endingWith: "/torrents/trackers") == 1)
    #expect(report.totalTorrentCount == 2)
    #expect(report.activeTorrentCount == 1)
    #expect(report.seedingTorrentCount == 1)
    #expect(report.pausedTorrentCount == 1)
    #expect(report.errorTorrentCount == 1)
    #expect(report.uploadSpeedBytesPerSecond == 4_096)

    let encoded = try PurePTAutomationService.encodeRedactedJSON(report)
    #expect(!encoded.contains("secret999"))

    _ = try await backend.getRecentlyActiveTorrents()
    let syncReq = try #require(
      transport.requests().first { $0.path.hasSuffix("/sync/maindata") }
    )
    #expect(syncReq.query == "rid=0")
  }

  @Test("Warm qBittorrent cache does not skew status counts or alter rid cursor")
  func warmQBittorrentCacheKeepsCursorAndUsesFreshListing() async throws {
    let hash = String(repeating: "e", count: 40)
    let transport = Issue174MockTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 7,
              "full_update": true,
              "server_state": {"dl_info_speed": 10, "up_info_speed": 20},
              "torrents": {
                "\(hash)": {
                  "name": "Stale.Cached",
                  "state": "pausedUP",
                  "progress": 1.0,
                  "size": 1000
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/app/preferences") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.1.0".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), try makeIssue174HTTPResponse(url: url))
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":300,"up_info_speed":900,"connection_status":"connected"}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash)",
                "name": "Fresh.Seeding",
                "state": "uploading",
                "progress": 1.0,
                "size": 1000,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": 50,
                "tracker": "https://tracker.ok.org/announce",
                "trackers_count": 1
              }
            ]
            """
        )
      }
      return try makeIssue174QBitJSONResponse(url: url, json: "{}")
    }

    let profile = makeIssue174QBitProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue174Service(
      scope: "issue174-warm-cache",
      profile: profile,
      backend: backend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await backend.getTorrentDelta(target: .all)
    let report = try await service.getStatus()
    #expect(transport.count(endingWith: "/torrents/info") == 1)
    #expect(report.totalTorrentCount == 1)
    #expect(report.activeTorrentCount == 1)
    #expect(report.seedingTorrentCount == 1)
    #expect(report.pausedTorrentCount == 0)
    #expect(report.downloadSpeedBytesPerSecond == 300)
    #expect(report.uploadSpeedBytesPerSecond == 900)

    _ = try await backend.getRecentlyActiveTorrents()
    let syncQueries = transport.requests()
      .filter { $0.path.hasSuffix("/sync/maindata") }
      .compactMap(\.query)
    #expect(syncQueries == ["rid=0", "rid=7"])
  }

  @Test("Transmission status derives counts from torrent-get while retaining global speeds")
  func transmissionStatusUsesConsistentCountsAndGlobalSpeeds() async throws {
    let hash = String(repeating: "f", count: 40)
    let transport = Issue174MockTransport { request, _ in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
      let method = payload["method"] as? String
      switch method {
      case "session-get":
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            {
              "result": "success",
              "arguments": {
                "dht-enabled": false,
                "pex-enabled": false,
                "lpd-enabled": false,
                "alt-speed-enabled": false
              }
            }
            """
        )
      case "session-stats":
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            {
              "result": "success",
              "arguments": {
                "activeTorrentCount": 0,
                "pausedTorrentCount": 1,
                "torrentCount": 1,
                "downloadSpeed": 2048,
                "uploadSpeed": 8192
              }
            }
            """
        )
      case "torrent-get":
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: """
            {
              "result": "success",
              "arguments": {
                "torrents": [
                  {
                    "id": 1,
                    "hashString": "\(hash)",
                    "name": "Ubuntu.ISO",
                    "status": 6,
                    "percentDone": 1.0,
                    "totalSize": 1000,
                    "leftUntilDone": 0,
                    "rateDownload": 0,
                    "rateUpload": 100
                  }
                ]
              }
            }
            """
        )
      default:
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"result":"success","arguments":{}}"#
        )
      }
    }

    let profile = ServerProfile(
      name: "Tx-Status",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue174Service(
      scope: "issue174-tx-status",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let report = try await service.getStatus()
    #expect(report.totalTorrentCount == 1)
    #expect(report.activeTorrentCount == 1)
    #expect(report.seedingTorrentCount == 1)
    #expect(report.pausedTorrentCount == 0)
    #expect(report.downloadSpeedBytesPerSecond == 2_048)
    #expect(report.uploadSpeedBytesPerSecond == 8_192)
  }

  @Test(
    "qBittorrent getTransferSpeeds clamps speeds, forwards timeout, and throws on bad JSON"
  )
  func qBittorrentGetTransferSpeedsContract() async throws {
    let transport = Issue174MockTransport { request, callIndex in
      let url = try #require(request.url)
      switch callIndex {
      case 1:
        return try makeIssue174QBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":-50,"connection_status":"connected"}"#
        )
      default:
        return try makeIssue174QBitJSONResponse(url: url, json: "not-json")
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue174QBitProfile(), transport: transport)
    let speeds = try await backend.getTransferSpeeds(timeout: 6.5)
    #expect(speeds == SessionTransferSpeeds(downloadSpeed: 0, uploadSpeed: 0))
    #expect(transport.requests().first?.timeout == 6.5)
    #expect(transport.count(endingWith: "/torrents/info") == 0)

    await #expect(throws: (any Error).self) {
      _ = try await backend.getTransferSpeeds(timeout: 6.5)
    }
  }
}
