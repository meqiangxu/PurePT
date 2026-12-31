import Foundation
import Testing

@testable import PurePTCore

private final class MockQBitTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let method: String
    let path: String
    let query: String?
    let bodyString: String
    let cookieHeader: String?
    let authorizationHeader: String?
    let httpShouldHandleCookies: Bool
    let timeoutInterval: TimeInterval
  }

  private let lock = NSLock()
  private var recorded: [RecordedRequest] = []
  private var handler:
    @Sendable (URLRequest, [RecordedRequest]) async throws -> (Data, HTTPURLResponse)

  init(
    handler:
      @escaping @Sendable (URLRequest, [RecordedRequest]) async throws -> (Data, HTTPURLResponse)
  ) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyData = request.httpBody ?? Data()
    let bodyString = String(data: bodyData, encoding: .utf8) ?? ""
    let entry = RecordedRequest(
      method: request.httpMethod ?? "GET",
      path: request.url?.path ?? "",
      query: request.url?.query,
      bodyString: bodyString,
      cookieHeader: request.value(forHTTPHeaderField: "Cookie"),
      authorizationHeader: request.value(forHTTPHeaderField: "Authorization"),
      httpShouldHandleCookies: request.httpShouldHandleCookies,
      timeoutInterval: request.timeoutInterval
    )
    let snapshot: [RecordedRequest] = lock.withLock {
      recorded.append(entry)
      return recorded
    }
    return try await handler(request, snapshot)
  }

  func requests() -> [RecordedRequest] {
    lock.withLock { recorded }
  }
}

private func makeQBitHTTPResponse(
  url: URL,
  statusCode: Int,
  headers: [String: String] = [:]
) -> HTTPURLResponse {
  guard
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  else {
    preconditionFailure("Failed to construct HTTPURLResponse for \(url)")
  }
  return response
}

private func makeQBitJSONResponse(
  url: URL,
  statusCode: Int = 200,
  json: String,
  headers: [String: String] = [:]
) -> (Data, HTTPURLResponse) {
  (Data(json.utf8), makeQBitHTTPResponse(url: url, statusCode: statusCode, headers: headers))
}

private final class AuthTestState: @unchecked Sendable {
  private let lock = NSLock()
  private var loginCount = 0
  private var activeSID = "sid-initial-1"
  private var expiredOnce = false

  func nextLoginSID() -> String {
    lock.withLock {
      loginCount += 1
      activeSID = "sid-session-\(loginCount)"
      return activeSID
    }
  }

  func currentSID() -> String {
    lock.withLock { activeSID }
  }

  func consumeFirstExpiration() -> Bool {
    lock.withLock {
      if !expiredOnce {
        expiredOnce = true
        return true
      }
      return false
    }
  }
}

private final class FallbackTestState: @unchecked Sendable {
  private let lock = NSLock()
  private var triggered = false

  func markTriggered() {
    lock.withLock { triggered = true }
  }

  func isTriggered() -> Bool {
    lock.withLock { triggered }
  }
}

private func makeQBitProfile(
  id: UUID = UUID(),
  name: String = "Test qB",
  host: String = "127.0.0.1",
  port: Int = 8080,
  rpcPath: String = "/api/v2",
  useHTTPS: Bool = false,
  username: String = "admin",
  password: String = "secret"
) -> ServerProfile {
  ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    rpcPath: rpcPath,
    useHTTPS: useHTTPS,
    username: username,
    password: password,
    engine: .qbittorrent
  )
}

@Suite("QBittorrentBackend & EngineKind Tests")
struct QBittorrentBackendTests {
  @Test("ServerProfile backward-compatible decoding and EngineKind defaults")
  func serverProfileBackwardCompatibility() throws {
    let legacyJSON = """
      {
        "id": "00000000-0000-0000-0000-000000000001",
        "name": "Legacy",
        "host": "127.0.0.1",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": "user"
      }
      """
    let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacyJSON.utf8))
    #expect(decoded.engine == .transmission)
    #expect(decoded.isLocalTransmission == true)

    let qbProfile = ServerProfile(
      name: "Local qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "",
      engine: .qbittorrent
    )
    #expect(qbProfile.rpcURL?.absoluteString == "http://127.0.0.1:8080/api/v2")
    #expect(qbProfile.isLocal == true)
    #expect(qbProfile.isLocalTransmission == false)

    let trSameHost = ServerProfile(
      name: "TR",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .transmission
    )
    #expect(qbProfile.matchesEndpoint(of: trSameHost) == false)

    let encoded = try JSONEncoder().encode(qbProfile)
    let redecoded = try JSONDecoder().decode(ServerProfile.self, from: encoded)
    #expect(redecoded.engine == .qbittorrent)
  }

  @Test("Cookie auth, cold-start coalescing, 403 re-auth, and SID isolation")
  func authCoalescingReauthAndIsolation() async throws {
    let state = AuthTestState()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let path = url.path

      if path.hasSuffix("/auth/login") {
        let currentSID = state.nextLoginSID()
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=\(currentSID); HttpOnly; Path=/"]
          )
        )
      }

      let cookie = request.value(forHTTPHeaderField: "Cookie")
      let expectedSID = state.currentSID()
      if cookie != "SID=\(expectedSID)" {
        return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
      }

      if path.hasSuffix("/transfer/info") {
        if state.consumeFirstExpiration() {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":1024,"up_info_speed":2048,"connection_status":"connected"}"#
        )
      }

      if path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }

      return makeQBitJSONResponse(url: url, json: "{}")
    }

    let profile = makeQBitProfile()
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    // Parallel cold-start calls coalesce into a single login
    async let reachable = backend.portTest()
    async let stats = backend.getSessionStats()
    let (isReachable, fetchedStats) = try await (reachable, stats)
    #expect(isReachable == true)
    #expect(fetchedStats.downloadSpeed == 1024)

    let allRequests = transport.requests()
    #expect(allRequests.allSatisfy { !$0.httpShouldHandleCookies })
    #expect(allRequests.allSatisfy { $0.authorizationHeader == nil })

    let loginRequests = allRequests.filter { $0.path.hasSuffix("/auth/login") }
    // 1 initial login + 1 re-auth after 403
    #expect(loginRequests.count == 2)
    let syncState = await backend.sessionSyncState
    #expect(syncState.rotationCount == 1)
    #expect(syncState.sessionID == "sid-session-2")

    // Profile update clears SID so no old SID leaks
    let otherProfile = makeQBitProfile(host: "10.0.0.5", username: "other", password: "pw2")
    await backend.updateProfile(otherProfile)
    let clearedState = await backend.sessionSyncState
    #expect(clearedState.sessionID == nil)
  }

  @Test("Login Fails. throws unauthorized and persistent 403 throws forbidden")
  func authFailureErrors() async {
    let badAuthTransport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      return (Data("Fails.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend1 = QBittorrentBackend(profile: makeQBitProfile(), transport: badAuthTransport)
    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await backend1.portTest()
    }

    let banTransport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(url: url, statusCode: 200, headers: ["Set-Cookie": "SID=abc"])
        )
      }
      return (Data("Banned".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
    }
    let backend2 = QBittorrentBackend(profile: makeQBitProfile(), transport: banTransport)
    await #expect(throws: TransmissionRPCError.forbidden) {
      _ = try await backend2.portTest()
    }
  }

  @Test("sync/maindata full snapshot and incremental partial delta merges")
  func syncMainDataFullAndDelta() async throws {
    let hash1 = String(repeating: "a", count: 40)
    let hash2 = String(repeating: "b", count: 40)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let query = url.query ?? ""
      if query.contains("rid=0") {
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash1)": {
                "name": "Ubuntu ISO",
                "state": "downloading",
                "progress": 0.25,
                "size": 1000,
                "total_size": 1000,
                "amount_left": 750,
                "dlspeed": 500,
                "upspeed": 100,
                "ratio": 0.1,
                "uploaded": 100,
                "downloaded": 250,
                "eta": 10,
                "save_path": "/downloads",
                "added_on": 1700000000,
                "tracker": "https://tracker.example.com/announce?passkey=secret123",
                "tags": "linux, iso",
                "dl_limit": 0,
                "up_limit": 20480,
                "ratio_limit": -2,
                "inactive_seeding_time_limit": -2
              },
              "\(hash2)": {
                "name": "Fedora ISO",
                "state": "pausedUP",
                "progress": 1.0,
                "size": 2000,
                "total_size": 2000,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": 0,
                "ratio": 2.0,
                "uploaded": 4000,
                "downloaded": 2000,
                "eta": 8640000,
                "save_path": "/downloads",
                "added_on": 1700000100,
                "tracker": "",
                "tags": ""
              }
            },
            "server_state": {
              "dl_info_speed": 500,
              "up_info_speed": 100,
              "alltime_dl": 2250,
              "alltime_ul": 4100,
              "free_space_on_disk": 999999
            }
          }
          """
        return makeQBitJSONResponse(url: url, json: json)
      }

      // Incremental rid=1 update: partial patch for hash1 (only progress/upspeed), remove hash2
      let deltaJSON = """
        {
          "rid": 2,
          "torrents": {
            "\(hash1)": {
              "progress": 0.75,
              "upspeed": 300,
              "state": "stalledUP"
            }
          },
          "torrents_removed": ["\(hash2)"],
          "server_state": {
            "dl_info_speed": 0,
            "up_info_speed": 300
          }
        }
        """
      return makeQBitJSONResponse(url: url, json: deltaJSON)
    }

    let profile = makeQBitProfile(username: "", password: "")
    let backend = QBittorrentBackend(profile: profile, transport: transport)

    let full = try await backend.getTorrentDelta(target: .all)
    #expect(full.torrents.count == 2)
    #expect(full.sessionStats?.torrentCount == 2)
    #expect(full.sessionStats?.pausedTorrentCount == 1)
    #expect(full.sessionStats?.activeTorrentCount == 1)

    let t2 = full.torrents.first { $0.id == TorrentID(hash2) }
    #expect(t2?.status == .stopped)
    #expect(t2?.eta == -1)

    let delta = try await backend.getRecentlyActiveTorrents()
    #expect(delta.removedIDs == [TorrentID(hash2)])
    #expect(delta.torrents.count == 1)
    let updatedT1 = try #require(delta.torrents.first)
    #expect(updatedT1.name == "Ubuntu ISO")
    #expect(updatedT1.downloadDir == "/downloads")
    #expect(updatedT1.labels == ["linux", "iso"])
    #expect(updatedT1.percentDone == 0.75)
    #expect(updatedT1.rateUpload == 300)
    #expect(updatedT1.status == .seed)
    #expect(updatedT1.uploadLimited == true)
    #expect(updatedT1.uploadLimit == 20)
    #expect(delta.sessionStats?.torrentCount == 1)
    #expect(delta.sessionStats?.uploadSpeed == 300)
  }

  @Test("PT Safe Mode fail-closed decoding and enforcement")
  func ptSafeModeFailClosedAndEnforce() async throws {
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        // Missing dht, pex, lsd keys -> must fail closed (unsafe)
        return makeQBitJSONResponse(url: url, json: #"{"save_path":"/data","listen_port":51413}"#)
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let config = try await backend.getSession()
    #expect(config.isPTSafe == false)
    #expect(config.dhtEnabled == true)
    #expect(config.pexEnabled == true)
    #expect(config.lpdEnabled == true)

    try await backend.enforcePTSafeMode()
    let setPrefReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/app/setPreferences") }
    )
    #expect(setPrefReq.bodyString.contains("dht"))
    #expect(setPrefReq.bodyString.contains("pex"))
    #expect(setPrefReq.bodyString.contains("lsd"))
  }

  @Test("qBittorrent 4.x vs 5.x endpoints and 404 fallback")
  func v4VsV5EndpointsAndFallback() async throws {
    let fallbackState = FallbackTestState()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        // Pretend we report 2.11.0 initially, but server actually rejects /stop with 404
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v4.6.7".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/stop") {
        fallbackState.markTriggered()
        return (Data("Not Found".utf8), makeQBitHTTPResponse(url: url, statusCode: 404))
      }
      return (Data("".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let id = TorrentID(String(repeating: "c", count: 40))
    try await backend.stopTorrents(ids: [id])

    #expect(fallbackState.isTriggered() == true)
    let pauseReq = transport.requests().last { $0.path.hasSuffix("/torrents/pause") }
    #expect(pauseReq != nil)

    // Subsequent startTorrents should now use v4 torrents/resume directly
    try await backend.startTorrents(ids: [id])
    let resumeReq = transport.requests().last { $0.path.hasSuffix("/torrents/resume") }
    #expect(resumeReq != nil)
  }

  @Test
  @MainActor
  func closedInspectorStopsPauseAfterVersionLookup() async {
    let hash = String(repeating: "e", count: 40)
    let controller = RemoteTaskController()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        let json = #"[{"hash":"\#(hash)","name":"Active","state":"downloading","progress":0.1}]"#
        return makeQBitJSONResponse(url: url, json: json)
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        await controller.close()
        return makeQBitJSONResponse(url: url, json: "2.11.0")
      }
      let list = url.path.hasSuffix("/trackers") || url.path.hasSuffix("/files")
      return makeQBitJSONResponse(url: url, json: list ? "[]" : "{}")
    }
    let profile = makeQBitProfile(username: "", password: "")
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    controller.open(
      torrentID: TorrentID(hash), initialTorrent: nil, server: profile, backend: backend)
    await controller.refreshDetail()
    await controller.pause()
    let requests = transport.requests()
    #expect(requests.contains { $0.path.hasSuffix("/app/webapiVersion") })
    #expect(!requests.contains { $0.method == "POST" })
  }

  @Test("Mobile inspector reloads the live state even with a warm qBittorrent cache")
  @MainActor
  func mobileInspectorRefresh() async {
    let hash = String(repeating: "d", count: 40)
    let transport = MockQBitTransport { request, history in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        let count = history.filter { $0.path.hasSuffix("/torrents/info") }.count
        let state = count == 1 ? "uploading" : "pausedUP"
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Sample","state":"\#(state)","progress":1.0}]"#
        )
      }
      let list = url.path.hasSuffix("/trackers") || url.path.hasSuffix("/files")
      return makeQBitJSONResponse(url: url, json: list ? "[]" : "{}")
    }
    let profile = makeQBitProfile(username: "", password: "")
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let controller = RemoteTaskController()
    controller.open(
      torrentID: TorrentID(hash), initialTorrent: nil, server: profile, backend: backend)
    await controller.refreshDetail()
    #expect(controller.detail?.canPause == true)
    await controller.refreshDetail()
    #expect(controller.detail?.canResume == true)
  }

  @Test(
    "Guarded automation pause checks secondary linked trackers on a cold qBittorrent cache",
    arguments: [true, false]
  )
  func guardedPauseChecksLinkedTrackers(isPrivate: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "linked-qbit")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let strict = TrackerHitAndRunOverride(
      trackerHost: "main.test",
      rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: isPrivate ? 2 : 0.5)
    )
    try store.saveHitAndRunPolicy(HitAndRunPolicy(trackerOverrides: [strict]))
    try store.saveTrackerProfiles([
      TrackerProfile(
        displayName: "Site", hostRules: [TrackerHostRule(host: "b.test")],
        linkedHitAndRunOverrideID: strict.id
      )
    ])
    let hash = String(repeating: "d", count: 40)
    let handler:
      @Sendable (URLRequest, [MockQBitTransport.RecordedRequest]) throws ->
        (Data, HTTPURLResponse) = { request, calls in
          let url = try #require(request.url)
          if url.path.hasSuffix("/torrents/info") {
            let secondPause = calls.contains { $0.path.hasSuffix("/torrents/trackers") }
            let seconds = secondPause ? 720000 : 288000
            return makeQBitJSONResponse(
              url: url,
              json: """
                [{"hash":"\(hash)","name":"Sample","state":"uploading","progress":1.0,
                  "size":4096,"total_size":4096,"amount_left":0,"seeding_time":\(seconds),
                  "ratio":0.2,"tracker":"https://a.test/announce","trackers_count":2}]
                """
            )
          }
          if url.path.hasSuffix("/torrents/trackers") {
            return makeQBitJSONResponse(
              url: url,
              json: """
                [{"url":"https://a.test/announce","status":2,"tier":0},
                 {"url":"https://b.test/announce","status":2,"tier":1}]
                """
            )
          }
          return makeQBitJSONResponse(url: url, json: #"{"is_private":\#(isPrivate)}"#)
        }
    let coldTransport = MockQBitTransport(handler: handler)
    let coldService = PurePTAutomationService(
      store: store, backendFactory: { QBittorrentBackend(profile: $0, transport: coldTransport) }
    )
    let report = try await coldService.findReclaimableSeeds()
    #expect(report.lockedHitAndRunCount == 1)

    let transport = MockQBitTransport(handler: handler)
    let service = PurePTAutomationService(
      store: store, backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )
    let result = try await service.pauseTorrents(pauseAll: true)
    #expect(result.pausedIDs.isEmpty)
    #expect(result.blockedProtectedTorrents.map(\.torrentID) == [hash])
    #expect(transport.requests().contains { $0.path.hasSuffix("/torrents/trackers") })
    #expect(
      !transport.requests().contains {
        $0.path.hasSuffix("/torrents/stop") || $0.path.hasSuffix("/torrents/pause")
      })

    // Inspector metadata may be cached from the first request. Current progress wins.
    let cleared = try await service.pauseTorrents(pauseAll: true)
    #expect(cleared.pausedIDs == [hash])

  }

  @Test(
    "Incomplete qBittorrent tracker lists fail closed for linked H&R rules",
    arguments: [
      #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#,
      #"""
      [{"url":"https://a.test/announce","status":2,"tier":0},
       {"url":"https://a.test/announce","status":2,"tier":1}]
      """#,
      #"""
      [{"url":"https://a.test/announce","status":2,"tier":0},
       {"url":"** [DHT] **","status":0,"tier":-1,"msg":"This torrent is private"}]
      """#,
      #"[{"url":"https://b.test/announce","status":2,"tier":1}]"#,
      #"""
      [{"url":"https://a.test/announce","status":2,"tier":0},
       {"url":"not-a-valid-url","status":2,"tier":1}]
      """#,
    ]
  )
  func incompleteTrackersRejectLinkedRules(incompleteTrackersJSON: String) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "incomplete-qbit")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let strict = TrackerHitAndRunOverride(
      trackerHost: "main.test",
      rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: 2.0)
    )
    try store.saveHitAndRunPolicy(
      HitAndRunPolicy(
        defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0),
        trackerOverrides: [strict]
      )
    )
    try store.saveTrackerProfiles([
      TrackerProfile(
        displayName: "Site", hostRules: [TrackerHostRule(host: "b.test")],
        linkedHitAndRunOverrideID: strict.id
      )
    ])
    let hash = String(repeating: "c", count: 40)
    final class FixtureState: @unchecked Sendable {
      let lock = NSLock()
      var returnComplete = false
      var seedingSeconds = 80 * 3600
      func snapshot() -> (Bool, Int) { lock.withLock { (returnComplete, seedingSeconds) } }
      func setComplete(_ value: Bool) { lock.withLock { returnComplete = value } }
      func setSeedingSeconds(_ value: Int) { lock.withLock { seedingSeconds = value } }
    }
    let state = FixtureState()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let (complete, seconds) = state.snapshot()
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(hash)","name":"Sample","state":"uploading","progress":1.0,
              "size":4096,"total_size":4096,"amount_left":0,"seeding_time":\(seconds),
              "ratio":0.2,"tracker":"https://a.test/announce","trackers_count":2}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        let json =
          complete
          ? """
          [{"url":"https://a.test/announce","status":2,"tier":0},
           {"url":"https://b.test/announce","status":2,"tier":1}]
          """
          : incompleteTrackersJSON
        return makeQBitJSONResponse(url: url, json: json)
      }
      return makeQBitJSONResponse(url: url, json: #"{"is_private":true}"#)
    }
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let service = PurePTAutomationService(store: store, backendFactory: { _ in backend })

    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.findReclaimableSeeds()
    }
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.pauseTorrents(pauseAll: true)
    }
    // safetyTorrents must also reject incomplete lists and must not cache them.
    let inventory = try await backend.safetyInventory()
    let id = try #require(TorrentID(validating: hash))
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.safetyTorrents(in: inventory, affectedIDs: [id])
    }
    #expect(!(await backend.hasCachedTrackers(for: hash)))
    #expect(
      !transport.requests().contains {
        $0.path.hasSuffix("/torrents/stop") || $0.path.hasSuffix("/torrents/pause")
      }
    )

    // Once the complete tracker list is returned, the 168h linked rule still blocks the 80h seed.
    state.setComplete(true)
    let blocked = try await service.pauseTorrents(pauseAll: true)
    #expect(blocked.pausedIDs.isEmpty)
    #expect(blocked.blockedProtectedTorrents.map(\.torrentID) == [hash])
    #expect(
      !transport.requests().contains {
        $0.path.hasSuffix("/torrents/stop") || $0.path.hasSuffix("/torrents/pause")
      }
    )

    // After the 168h obligation clears, pausing succeeds.
    state.setSeedingSeconds(200 * 3600)
    let cleared = try await service.pauseTorrents(pauseAll: true)
    #expect(cleared.pausedIDs == [hash])
  }

  @Test("Mobile errors skip tracker requests for healthy single-tracker rows")
  func mobileHealthyInventory() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "mobile-healthy")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let rows = (1...120).map { index in
      let hash = String(format: "%040d", index)
      return """
        {"hash":"\(hash)","state":"uploading","tracker":"https://a.test/announce",
         "trackers_count":1}
        """
    }.joined(separator: ",")
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[\(rows)]")
      }
      return makeQBitJSONResponse(
        url: url, json: #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#)
    }
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { _ in backend }
    ).checkErrors()
    #expect(result.affectedTaskCount == 0)
    #expect(result.totalTaskCount == 120)
    #expect(transport.requests().count == 1)
  }

  @Test("A revoked server cannot receive a second qB login after a forbidden response")
  func mobileRevokedLogin() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "mobile-login")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "reader", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        return makeQBitJSONResponse(url: url, json: "Ok.")
      }
      try store.saveProfiles([])
      return makeQBitJSONResponse(url: url, statusCode: 403, json: "")
    }
    let service = MobileReadOnlyQueryService(
      store: store, backendFactory: { QBittorrentBackend(profile: $0, transport: transport) })
    let result = await service.checkErrors()
    #expect(result.availability == .unconfigured)
    #expect(transport.requests().filter { $0.path.hasSuffix("/auth/login") }.count == 1)
  }

  @Test("Transfer status discards qB rows collected before a tracker probe reauthenticates")
  func mobileTrackerReauth() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "mobile-reauth")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "reader", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let transport = MockQBitTransport { request, calls in
      let url = try #require(request.url)
      let restarted = calls.filter { $0.path.hasSuffix("/auth/login") }.count > 1
      let json: String
      switch url.lastPathComponent {
      case "login": json = "Ok."
      case "preferences": json = "{}"
      case "speedLimitsMode": json = restarted ? "0" : "1"
      case "version": json = "v5.0.0"
      case "webapiVersion": json = "2.11.0"
      case "maindata":
        if restarted {
          json = #"{"rid":2,"full_update":true,"torrents":{}}"#
        } else {
          let hash = String(repeating: "a", count: 40)
          json = """
            {"rid":1,"full_update":true,"torrents":{"\(hash)":{"state":"uploading",
             "trackers_count":1,"tracker":"","upspeed":50,"dlspeed":0}}}
            """
        }
      case "trackers":
        if !restarted { return makeQBitJSONResponse(url: url, statusCode: 403, json: "") }
        json = "[]"
      default:
        Issue.record("Unexpected request")
        json = "{}"
      }
      return makeQBitJSONResponse(url: url, json: json)
    }
    // Exercise the mock inventory under simulator load without racing the 10s UI timeout.
    let result = await MobileReadOnlyQueryService(
      store: store, backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      requestTimeout: 120
    ).getTransferStatus()
    #expect(result.availability == .empty)
    #expect(result.isTurtleModeEnabled == false)
    #expect(result.totalTaskCount == 0)
    #expect(result.uploadSpeedBytesPerSecond == 0)
    #expect(transport.requests().filter { $0.path.hasSuffix("/sync/maindata") }.count == 2)
  }

  @Test("Direct H&R overrides use complete qB summaries without per-task inspection")
  func mobileCompleteRuleInventory() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "mobile-rules")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let strict = TrackerHitAndRunOverride(
      trackerHost: "a.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: nil))
    try store.saveHitAndRunPolicy(HitAndRunPolicy(trackerOverrides: [strict]))
    let rows = (1...12).map { index in
      let hash = String(format: "%040d", index)
      return """
        {"hash":"\(hash)","state":"uploading","tracker":"https://a.test/announce",
         "trackers_count":1,"is_private":true,"size":1024,"progress":1.0,
         "amount_left":0,"seeding_time":288000,"ratio":0.2}
        """
    }.joined(separator: ",")
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[\(rows)]")
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url, json: #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#)
      }
      return makeQBitJSONResponse(url: url, json: #"{"is_private":true}"#)
    }
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let service = PurePTAutomationService(store: store, backendFactory: { _ in backend })
    let report = try await service.listTorrents(
      filter: TorrentListFilter(hitAndRunStatus: "protected"))
    #expect(report.totalMatchingCount == 12)
    #expect(transport.requests().filter { !$0.path.hasSuffix("/torrents/info") }.count == 0)
  }

  @Test("List and reclaim reject qB summaries when a new rule requires secondary trackers")
  func mobileReportRuleChange() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "report-rule-change")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let strict = TrackerHitAndRunOverride(
      trackerHost: "b.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: nil))
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      #expect(url.path.hasSuffix("/torrents/info"))
      try store.saveHitAndRunPolicy(HitAndRunPolicy(trackerOverrides: [strict]))
      let json = """
        [{"hash":"\(String(repeating: "a", count: 40))","state":"uploading",
         "tracker":"https://a.test/announce","trackers_count":2,"is_private":true,
         "size":1024,"progress":1.0,"amount_left":0,"seeding_time":288000,"ratio":0.2}]
        """
      return makeQBitJSONResponse(url: url, json: json)
    }
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let service = PurePTAutomationService(store: store, backendFactory: { _ in backend })
    try store.saveHitAndRunPolicy(HitAndRunPolicy())
    await #expect(throws: PurePTAutomationError.self) {
      try await service.listTorrents(filter: TorrentListFilter(hitAndRunStatus: "protected"))
    }
    try store.saveHitAndRunPolicy(HitAndRunPolicy())
    await #expect(throws: PurePTAutomationError.self) {
      try await service.findReclaimableSeeds()
    }
    #expect(transport.requests().count == 2)
  }

  @Test("Opening Errors again refreshes a warm healthy secondary tracker")
  @MainActor
  func mobileWarmErrors() async throws {
    let hash = String(repeating: "e", count: 40)
    let transport = MockQBitTransport { request, calls in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let json = """
          {"rid":1,"full_update":true,"torrents":{"\(hash)":{"state":"uploading",
           "tracker":"https://a.test/announce","trackers_count":2}}}
          """
        return makeQBitJSONResponse(url: url, json: json)
      }
      let count = calls.filter { $0.path.hasSuffix("/torrents/trackers") }.count
      if count == 3 {
        return makeQBitJSONResponse(
          url: url, json: #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#)
      }
      if count == 4 { throw URLError(.timedOut) }
      let json = """
        [{"url":"https://a.test/announce","status":2,"tier":0},
         {"url":"https://b.test/announce","status":\(count == 2 ? 4 : 2),"tier":1}]
        """
      return makeQBitJSONResponse(url: url, json: json)
    }
    let browser = RemoteTransferBrowser(
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
      initialSceneActivity: .inactive)
    browser.configureServer(makeQBitProfile(username: "", password: ""))
    browser.setFilter(.errors)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.visibleRows.isEmpty)
    await browser.refreshNow(forceFullSync: true)
    #expect(browser.visibleRows.count == 1)
    let lastVerified = browser.freshnessState.lastUpdatedDate
    for _ in 0..<2 {
      await browser.refreshNow(forceFullSync: true)
      #expect(browser.freshnessState.isStale)
      #expect(browser.freshnessState.lastUpdatedDate == lastVerified)
      #expect(browser.visibleRows.count == 1)
    }
    await browser.refreshNow(forceFullSync: true)
    #expect(!browser.freshnessState.isStale)
    #expect(browser.visibleRows.isEmpty)
  }

  @Test("Mobile errors verify secondary trackers beyond the summary probe limit")
  @MainActor
  func mobileErrorInventory() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "mobile-errors")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = makeQBitProfile(username: "", password: "")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profile])
    let rows = (1...9).map { index in
      let hash = String(repeating: String(index), count: 40)
      return """
        {"hash":"\(hash)","state":"uploading","tracker":"https://a.test/announce",
         "trackers_count":2}
        """
    }.joined(separator: ",")
    for complete in [true, false] {
      let transport = MockQBitTransport { request, _ in
        let url = try #require(request.url)
        if url.path.hasSuffix("/torrents/info") {
          return makeQBitJSONResponse(url: url, json: "[\(rows)]")
        }
        if url.path.hasSuffix("/sync/maindata") {
          let items = (1...9).map { index in
            let hash = String(repeating: String(index), count: 40)
            return """
              "\(hash)":{"state":"uploading","tracker":"https://a.test/announce",
              "trackers_count":2}
              """
          }.joined(separator: ",")
          return makeQBitJSONResponse(
            url: url, json: #"{"rid":1,"full_update":true,"torrents":{\#(items)}}"#)
        }
        #expect(url.path.hasSuffix("/torrents/trackers"))
        let json =
          complete
          ? """
          [{"url":"https://a.test/announce","status":2,"tier":0},
           {"url":"https://b.test/announce","status":4,"tier":1,"msg":"Permission denied"}]
          """
          : #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#
        return makeQBitJSONResponse(url: url, json: json)
      }
      let backend = QBittorrentBackend(profile: profile, transport: transport)
      // Exercise the mock inventory under simulator load without racing the 10s UI timeout.
      let result = await MobileReadOnlyQueryService(
        store: store, backendFactory: { _ in backend }, requestTimeout: 120
      ).checkErrors()
      #expect(result.availability == (complete ? .live : .unknown))
      #expect(result.affectedTaskCount == (complete ? 9 : nil))
      #expect(result.trackerErrorCount == (complete ? 9 : nil))
      #expect(result.canOpenFilteredErrorsInApp == complete)
      if complete {
        let browser = RemoteTransferBrowser(
          backendFactory: { QBittorrentBackend(profile: $0, transport: transport) },
          initialSceneActivity: .inactive)
        browser.configureServer(profile)
        browser.setFilter(.errors)
        await browser.refreshNow(forceFullSync: true)
        #expect(browser.visibleRows.count == result.affectedTaskCount)
      }
    }
  }

  @Test("loadTargetsWithTrackers refreshes stale cached trackers_count before validating")
  func loadTargetsWithTrackersRefreshesStaleSnapshot() async throws {
    let hash = String(repeating: "f", count: 40)
    final class SnapshotState: @unchecked Sendable {
      let lock = NSLock()
      var liveTrackersCount = 1
      var returnCompleteTrackers = true
      func snapshot() -> (Int, Bool) {
        lock.withLock { (liveTrackersCount, returnCompleteTrackers) }
      }
      func update(count: Int? = nil, complete: Bool) {
        lock.withLock {
          if let count { liveTrackersCount = count }
          returnCompleteTrackers = complete
        }
      }
    }
    let state = SnapshotState()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let (count, complete) = state.snapshot()
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid":1,"full_update":true,"torrents":{"\(hash)":{
              "name":"Sample","state":"uploading","progress":1.0,"size":4096,"total_size":4096,
              "amount_left":0,"seeding_time":288000,"ratio":0.2,
              "tracker":"https://a.test/announce","trackers_count":1}}}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(hash)","name":"Sample","state":"uploading","progress":1.0,
              "size":4096,"total_size":4096,"amount_left":0,"seeding_time":288000,
              "ratio":0.2,"tracker":"https://a.test/announce","trackers_count":\(count)}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        let json =
          complete
          ? """
          [{"url":"https://a.test/announce","status":2,"tier":0},
           {"url":"https://b.test/announce","status":2,"tier":1}]
          """
          : #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#
        return makeQBitJSONResponse(url: url, json: json)
      }
      return makeQBitJSONResponse(url: url, json: #"{"is_private":true}"#)
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    let initial = try await backend.getTorrentDelta(target: .all).torrents
    #expect(initial.count == 1)

    // Secondary tracker was added remotely after sync/maindata cached trackers_count == 1.
    state.update(count: 2, complete: false)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await DaemonSafetyOperations.loadTargetsWithTrackers(initial, using: backend)
    }

    state.update(complete: true)
    let verified = try await DaemonSafetyOperations.loadTargetsWithTrackers(
      initial, using: backend
    )
    #expect(verified.first?.trackerStats.count == 2)
  }

  @Test(
    "Missing, null, or negative trackers_count fails closed during tracker verification",
    arguments: ["", #","trackers_count":null"#, #","trackers_count":-1"#]
  )
  func missingNullOrNegativeTrackersCountFailsClosed(countField: String) async throws {
    let hash = String(repeating: "a", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(hash)","name":"Sample","state":"uploading","progress":1.0,
              "size":4096,"total_size":4096,"amount_left":0,"seeding_time":288000,
              "ratio":0.2,"tracker":"https://a.test/announce"\(countField)}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"https://a.test/announce","status":2,"tier":0}]"#
        )
      }
      return makeQBitJSONResponse(url: url, json: #"{"is_private":true}"#)
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    let inventory = try await backend.safetyInventory()
    let id = try #require(TorrentID(validating: hash))
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.safetyTorrents(in: inventory, affectedIDs: [id])
    }
    let target = try #require(inventory.snapshots.first?.toTorrent())
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await DaemonSafetyOperations.loadTargetsWithTrackers([target], using: backend)
    }
    #expect(!(await backend.hasCachedTrackers(for: hash)))
  }

  @Test("Duplicate torrents/info patches fail closed without mutating cached snapshots")
  func duplicateTorrentInfoPatchesDoNotMutateCache() async throws {
    let hashA = String(repeating: "1", count: 40)
    let hashB = String(repeating: "2", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid":1,"full_update":true,"torrents":{
              "\(hashA)":{"name":"A","state":"uploading","progress":1.0,"size":4096,
                "total_size":4096,"amount_left":0,"seeding_time":288000,"ratio":0.2,
                "tracker":"https://a.test/announce","trackers_count":2},
              "\(hashB)":{"name":"B","state":"uploading","progress":1.0,"size":4096,
                "total_size":4096,"amount_left":0,"seeding_time":288000,"ratio":0.2,
                "tracker":"https://a.test/announce","trackers_count":2}
            }}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"hash":"\(hashA)","name":"A","state":"stoppedUP","progress":1.0,"size":4096,
               "total_size":4096,"amount_left":0,"seeding_time":288000,"ratio":0.2,
               "tracker":"https://a.test/announce","trackers_count":1},
              {"hash":"\(hashB)","name":"B","state":"uploading","progress":1.0,"size":4096,
               "total_size":4096,"amount_left":0,"seeding_time":288000,"ratio":0.2,
               "tracker":"https://a.test/announce","trackers_count":2},
              {"hash":"\(hashB)","name":"B-dup","state":"uploading","progress":1.0,"size":4096,
               "total_size":4096,"amount_left":0,"seeding_time":288000,"ratio":0.2,
               "tracker":"https://a.test/announce","trackers_count":2}
            ]
            """
        )
      }
      return makeQBitJSONResponse(url: url, json: #"{"is_private":true}"#)
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    let initial = try await backend.getTorrentDelta(target: .all).torrents
    #expect(initial.count == 2)

    await #expect(throws: TransmissionRPCError.self) {
      _ = try await DaemonSafetyOperations.loadTargetsWithTrackers(initial, using: backend)
    }
    let cachedState = await backend.cachedSnapshotStateForTesting(hash: hashA)
    #expect(cachedState.trackersCount == 2)
    #expect(cachedState.state == "uploading")
    #expect(cachedState.pausedCount == 0)
  }

  @Test("Inspector enrichment filters pseudo-trackers and builds TorrentPieceMap")
  func inspectorEnrichmentAndPseudoTrackers() async throws {
    let hash = String(repeating: "d", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{
              "hash": "\(hash)",
              "name": "Sample",
              "state": "uploading",
              "progress": 1.0,
              "size": 4096,
              "total_size": 4096,
              "amount_left": 0,
              "dlspeed": 0,
              "upspeed": 512,
              "ratio": 1.5,
              "uploaded": 6144,
              "downloaded": 4096,
              "eta": -1,
              "save_path": "/downloads",
              "added_on": 1700000000
            }]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"url": "** [DHT] **", "status": 0, "tier": -1},
              {"url": "** [PeX] **", "status": 0, "tier": -1},
              {"url": "** [LSD] **", "status": 0, "tier": -1},
              {
                "url": "https://pt.example.org/announce?passkey=abc123",
                "status": 2,
                "tier": 0,
                "num_peers": 12,
                "num_seeds": 10,
                "num_leeches": 2
              }
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"save_path":"/downloads","piece_size":1024,"pieces_num":4,"is_private":true}"#
        )
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"index":0,"name":"movie.mkv","size":4096,"progress":1.0,"priority":6}]"#
        )
      }
      if url.path.hasSuffix("/sync/torrentPeers") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "peers": {
                "1.2.3.4:51413": {
                  "ip": "1.2.3.4",
                  "port": 51413,
                  "client": "qBittorrent/5.0",
                  "progress": 1.0,
                  "dl_speed": 0,
                  "up_speed": 512,
                  "flags": "u E P",
                  "connection": "uTP"
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/pieceStates") {
        return makeQBitJSONResponse(url: url, json: "[2,0,2,2]")
      }
      return makeQBitJSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let id = TorrentID(hash)
    let fetched = try await backend.getTorrents(
      ids: [id],
      includeFiles: true,
      includeFileStats: true,
      includePeers: true,
      includePieces: true
    )
    let torrent = try #require(fetched.first)
    #expect(torrent.isPrivate == true)
    #expect(torrent.trackerStats.count == 1)
    #expect(torrent.trackerStats.first?.displayHost == "pt.example.org")
    #expect(torrent.files.count == 1)
    #expect(torrent.fileStats.first?.priority == TorrentFilePriority.high.rawValue)
    #expect(torrent.peers.first?.isEncrypted == true)
    #expect(torrent.peers.first?.isUTP == true)

    let pieceMap = try #require(
      TorrentPieceMap(
        torrentID: torrent.id,
        piecesBase64: torrent.pieces ?? "",
        pieceCount: torrent.pieceCount,
        pieceSize: torrent.pieceSize
      )
    )
    #expect(pieceMap.completedCount == 3)
    #expect(pieceMap.hasPiece(at: 0) == true)
    #expect(pieceMap.hasPiece(at: 1) == false)
    #expect(pieceMap.hasPiece(at: 2) == true)
    #expect(pieceMap.hasPiece(at: 3) == true)
  }

  @Test("SensitiveTextRedactor redacts SID= tokens")
  func sidRedaction() {
    let raw = "Cookie: SID=superSecretSessionToken123; path=/"
    let redacted = SensitiveTextRedactor.redactSensitiveText(raw)
    #expect(!redacted.contains("superSecretSessionToken123"))
    #expect(redacted.contains("REDACTED"))
  }

  @Test("Multi-cookie Set-Cookie header extraction and rid>0 403 preserves delta cache")
  func multiCookieAndDelta403Reauth() async throws {
    let hash1 = String(repeating: "f", count: 40)
    let state = AuthTestState()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        let sid = state.nextLoginSID()
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: [
              "Set-Cookie": "theme=dark; Path=/, SID=\(sid); HttpOnly; Path=/"
            ]
          )
        )
      }

      if (url.query ?? "").contains("rid=0") {
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(hash1)": {
                "name": "Existing Torrent",
                "state": "downloading",
                "progress": 0.5,
                "size": 1000,
                "total_size": 1000,
                "amount_left": 500,
                "dlspeed": 100,
                "upspeed": 50,
                "save_path": "/downloads"
              }
            },
            "server_state": {"dl_info_speed": 100, "up_info_speed": 50}
          }
          """
        return makeQBitJSONResponse(url: url, json: json)
      }

      if url.path.hasSuffix("/sync/maindata"), (url.query ?? "").contains("rid=1") {
        if state.consumeFirstExpiration() {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        let deltaJSON = """
          {
            "rid": 2,
            "torrents": {
              "\(hash1)": {
                "upspeed": 250
              }
            },
            "server_state": {"up_info_speed": 250}
          }
          """
        return makeQBitJSONResponse(url: url, json: deltaJSON)
      }

      return makeQBitJSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeQBitProfile(), transport: transport)
    let full = try await backend.getTorrentDelta(target: .all)
    #expect(full.torrents.count == 1)

    // rid=1 hits 403 -> re-authenticates via multi-cookie Set-Cookie, preserves cache, merges delta
    let delta = try await backend.getRecentlyActiveTorrents()
    #expect(delta.torrents.count == 1)
    #expect(delta.torrents.first?.name == "Existing Torrent")
    #expect(delta.torrents.first?.rateUpload == 250)
    #expect(delta.sessionStats?.torrentCount == 1)
  }

  @Test("addTorrent, setSession, setTorrentLabels, and setTorrentTrackers mutations")
  func mutationsAndTrackerValidation() async throws {
    let hash = String(repeating: "1", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{
              "hash": "\(hash)",
              "name": "Mutated",
              "state": "uploading",
              "progress": 1.0,
              "size": 1024,
              "tags": "oldtag, keep"
            }]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"https://old.example.org/announce","status":2,"tier":0}]"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1},
              {"index":1,"name":"f1.bin","size":10,"progress":0,"priority":1}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let id = TorrentID(hash)

    // Minimal valid bencoded .torrent with two files (f0.bin, f1.bin).
    let infoDict = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineed6:lengthi10e4:pathl6:f1.bineee"
        + "4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e").utf8
    )
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))
    let addRes = try await backend.addTorrent(
      metainfoBase64: torrentBytes.base64EncodedString(),
      downloadDir: "/downloads",
      paused: true,
      labels: ["linux"],
      filesUnwanted: [1]
    )
    #expect(addRes.name == "test")

    let magnetRes = try await backend.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:\(hash)&dn=Ubuntu",
      downloadDir: "/downloads",
      paused: false,
      labels: []
    )
    #expect(magnetRes.id == id)
    #expect(magnetRes.name == "Ubuntu")

    try await backend.setSession(
      SessionUpdate(
        dhtEnabled: false,
        speedLimitDownEnabled: true,
        speedLimitDown: 500,
        altSpeedEnabled: true
      )
    )
    try await backend.setTorrentLabels(ids: [id], labels: ["keep", "newtag"])
    try await backend.setTorrentTrackers(
      ids: [id],
      update: TorrentTrackerUpdate(
        trackerAdd: ["https://added.example.org/announce"],
        trackerRemove: [0],
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: "https://edited.example.org/announce")
        ]
      )
    )

    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentTrackers(
        ids: [id],
        update: TorrentTrackerUpdate(trackerList: "https://list.example.org/announce")
      )
    }

    let paths = transport.requests().map(\.path)
    #expect(paths.contains { $0.hasSuffix("/torrents/add") })
    #expect(paths.contains { $0.hasSuffix("/torrents/filePrio") })
    #expect(paths.contains { $0.hasSuffix("/app/setPreferences") })
    #expect(paths.contains { $0.hasSuffix("/transfer/toggleSpeedLimitsMode") })
    #expect(paths.contains { $0.hasSuffix("/torrents/removeTags") })
    #expect(paths.contains { $0.hasSuffix("/torrents/addTags") })
    #expect(paths.contains { $0.hasSuffix("/torrents/addTrackers") })
    #expect(paths.contains { $0.hasSuffix("/torrents/removeTrackers") })
    #expect(paths.contains { $0.hasSuffix("/torrents/editTracker") })
  }

  @Test("getTorrents(ids: nil) is stateless and does not reset lastRid")
  func testGetTorrentsNilIsStateless() async throws {
    let hash = String(repeating: "a", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let rid =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "rid" })?.value ?? "0"
        if rid == "0" {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 5,
                "full_update": true,
                "torrents": {
                  "\(hash)": { "name": "Item", "state": "uploading", "size": 100 }
                },
                "server_state": { "free_space_on_disk": 999 }
              }
              """
          )
        }
        return makeQBitJSONResponse(url: url, json: #"{"rid":6,"torrents":{}}"#)
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Item","state":"uploading","size":100}]"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    let stateless = try await backend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    #expect(stateless.count == 1)
    _ = try await backend.getRecentlyActiveTorrents()

    let maindataQueries = transport.requests()
      .filter { $0.path.hasSuffix("/sync/maindata") }
      .map(\.query)
    #expect(maindataQueries == ["rid=0", "rid=5"])
  }

  @Test("Failed getTorrentDelta(.all) preserves lastRid and BackendCapabilities are accurate")
  func testFailedFullSyncPreservesRidAndCapabilities() async throws {
    #expect(EngineKind.transmission.capabilities.supportsLocationChangeWithoutMove)
    #expect(!EngineKind.qbittorrent.capabilities.supportsLocationChangeWithoutMove)

    let failFlag = LockedCounter()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let rid =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "rid" })?.value ?? "0"
        if rid == "0" && failFlag.value > 0 {
          return (Data("boom".utf8), makeQBitHTTPResponse(url: url, statusCode: 500))
        }
        return makeQBitJSONResponse(url: url, json: #"{"rid":7,"full_update":true,"torrents":{}}"#)
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    failFlag.increment()
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.getTorrentDelta(target: .all)
    }
    failFlag.reset()
    _ = try await backend.getRecentlyActiveTorrents()
    let queries = transport.requests()
      .filter { $0.path.hasSuffix("/sync/maindata") }
      .map(\.query)
    #expect(queries == ["rid=0", "rid=0", "rid=7"])
  }

  @Test("setLocation rejects move=false and invalidates stale properties on move=true")
  func testSetLocationCapabilityAndCacheInvalidation() async throws {
    let hash = String(repeating: "b", count: 40)
    let id = TorrentID(hash)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash)": {
                  "name": "Movie",
                  "state": "uploading",
                  "save_path": "/old",
                  "size": 100
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{
              "hash": "\(hash)",
              "name": "Movie",
              "state": "uploading",
              "save_path": "/old",
              "size": 100
            }]
            """
        )
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"save_path":"/old","piece_size":16384,"pieces_num":10,"is_private":true}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setLocation(ids: [id], location: "/new", move: false)
    }
    #expect(!transport.requests().contains { $0.path.hasSuffix("/torrents/setLocation") })

    _ = try await backend.getTorrents(
      ids: [id],
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    try await backend.setLocation(ids: [id], location: "/new", move: true)
    let afterMove = try await backend.getTorrents(
      ids: [id],
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    #expect(afterMove.first?.downloadDir == "/new")
  }

  @Test("Multi-key isPrivate decoding and qBittorrent 4.x fail-closed H&R protection")
  func testMultiKeyPrivacyAndFailClosedHR() async throws {
    let hashUnknown = String(repeating: "1", count: 40)
    let hashCamelFalse = String(repeating: "2", count: 40)
    let hashSnakeTrue = String(repeating: "3", count: 40)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hashUnknown)": { "name": "Unknown", "state": "uploading", "size": 100 },
                "\(hashCamelFalse)": {
                  "name": "Public",
                  "state": "uploading",
                  "size": 100,
                  "isPrivate": false
                },
                "\(hashSnakeTrue)": {
                  "name": "Private",
                  "state": "uploading",
                  "size": 100,
                  "is_private": true
                }
              }
            }
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let delta = try await backend.getTorrentDelta(target: .all)
    let byID = Dictionary(uniqueKeysWithValues: delta.torrents.map { ($0.id.rawValue, $0) })

    let unknownTorrent = try #require(byID[hashUnknown])
    #expect(!unknownTorrent.isPrivate)
    #expect(unknownTorrent.isPrivateUnknown)

    let publicTorrent = try #require(byID[hashCamelFalse])
    #expect(!publicTorrent.isPrivate)
    #expect(!publicTorrent.isPrivateUnknown)

    let privateTorrent = try #require(byID[hashSnakeTrue])
    #expect(privateTorrent.isPrivate)
    #expect(!privateTorrent.isPrivateUnknown)

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0),
      privateTorrentsOnly: true
    )
    #expect(policy.evaluate(for: unknownTorrent).status == .protected)
    #expect(policy.evaluate(for: publicTorrent).status == .notApplicable)
    #expect(policy.evaluate(for: privateTorrent).status == .protected)
  }

  @Test("QBittorrentWebAPIVersion parses pre-release suffixes and MagnetLinkParser supports v2")
  func testWebAPIVersionAndV2Magnets() {
    #expect(
      QBittorrentWebAPIVersion(parsing: "2.11.0-alpha1")
        == QBittorrentWebAPIVersion(major: 2, minor: 11, patch: 0))
    #expect(
      QBittorrentWebAPIVersion(parsing: "v2.11.0-rc.1")
        == QBittorrentWebAPIVersion(major: 2, minor: 11, patch: 0))
    #expect(
      QBittorrentWebAPIVersion(parsing: "2.9.3rc1")
        == QBittorrentWebAPIVersion(major: 2, minor: 9, patch: 3))
    #expect(
      QBittorrentWebAPIVersion(parsing: "2.9.3+git")
        == QBittorrentWebAPIVersion(major: 2, minor: 9, patch: 3))
    #expect(QBittorrentWebAPIVersion(parsing: "") == nil)
    #expect(QBittorrentWebAPIVersion(parsing: "invalid") == nil)
    #expect(QBittorrentWebAPIVersion(parsing: "2") == nil)
    #expect(QBittorrentWebAPIVersion(parsing: "2.x.0") == nil)

    let v2Hash = String(repeating: "f", count: 64)
    let v1Hash = String(repeating: "a", count: 40)
    let v2Parsed = MagnetLinkParser.parse("magnet:?xt=urn:btmh:1220\(v2Hash)&dn=PureV2")
    #expect(v2Parsed?.infoHash == v2Hash)
    #expect(v2Parsed?.name == "PureV2")

    let hybridParsed = MagnetLinkParser.parse(
      "magnet:?xt=urn:btmh:1220\(v2Hash)&xt=urn:btih:\(v1Hash)&dn=Hybrid"
    )
    #expect(hybridParsed?.infoHash == v1Hash)
  }

  @Test(
    "addTorrent aborts if the profile changes during version discovery",
    arguments: ["webapiVersion", "version"], [false, true])
  func addTorrentProfileChangeDuringVersionLookup(probe: String, useMagnet: Bool) async {
    let gate = QBitAsyncGate()
    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/\(probe)") {
        #expect(url.host == "a.example.org")
        await gate.signalEnteredAndWait()
      }
      if url.path.hasSuffix("/torrents/add") {
        Issue.record("Unexpected torrent add on \(url.host ?? "unknown host")")
      }
      let body = url.path.hasSuffix("/webapiVersion") ? "2.11.0" : "v5.0.0"
      return (Data(body.utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(host: "a.example.org", username: "", password: ""),
      transport: transport
    )
    let task = Task {
      if useMagnet {
        return try await backend.addTorrent(
          filenameOrMagnet: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
          downloadDir: nil, paused: true, labels: []
        )
      }
      return try await backend.addTorrent(
        metainfoBase64: "ZGU=", downloadDir: nil, paused: true, labels: [], filesUnwanted: []
      )
    }
    await gate.waitUntilEntered()
    await backend.updateProfile(makeQBitProfile(host: "b.example.org", username: "", password: ""))
    await gate.open()
    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await task.value
    }
  }

  @Test("A revoked add is not retried after qBittorrent reauthentication")
  func revokedAddAfterReauthentication() async {
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(url: url, statusCode: 200, headers: ["Set-Cookie": "SID=test"])
        )
      }
      let status = url.path.hasSuffix("/torrents/add") ? 403 : 200
      return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: status))
    }
    let backend = QBittorrentBackend(profile: makeQBitProfile(), transport: transport)
    await #expect(throws: CancellationError.self) {
      _ = try await backend.addTorrent(
        metainfoBase64: "ZGU=", downloadDir: nil, paused: true, labels: [], filesUnwanted: [],
        canSubmit: { !transport.requests().contains { $0.path.hasSuffix("/torrents/add") } }
      )
    }
    #expect(transport.requests().filter { $0.path.hasSuffix("/auth/login") }.count == 2)
    #expect(transport.requests().filter { $0.path.hasSuffix("/torrents/add") }.count == 1)
  }

  @Test("addTorrent sends both stopped and paused when webapiVersion fails and redacts passkeys")
  func testAddTorrentFallbackAndPasskeyRedaction() async throws {
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("err".utf8), makeQBitHTTPResponse(url: url, statusCode: 500))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let passkeyURL = "https://pt.example.org/download.php?id=1&passkey=supersecret12345"
    let result = try await backend.addTorrent(
      filenameOrMagnet: passkeyURL,
      downloadDir: nil,
      paused: true,
      labels: []
    )
    #expect(!result.name.contains("supersecret12345"))

    let addRequest = try #require(
      transport.requests().first { $0.path.hasSuffix("/torrents/add") }
    )
    let body = addRequest.bodyString
    #expect(body.contains("stopped=true"))
    #expect(body.contains("paused=true"))
  }

  @Test(
    "Partial setTorrentSeedingLimits preserves existing limits and groups heterogeneous batches")
  func testPartialSeedingLimitsPreservation() async throws {
    let hash1 = String(repeating: "1", count: 40)
    let hash2 = String(repeating: "2", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash1)": {
                  "name": "T1",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.5,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 60
                },
                "\(hash2)": {
                  "name": "T2",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 2.0,
                  "seeding_time_limit": 2880,
                  "inactive_seeding_time_limit": 120
                }
              }
            }
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash1), TorrentID(hash2)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.5)
    )

    let limitPosts = transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }
    #expect(limitPosts.count == 2)
    let body1 = limitPosts[0].bodyString
    let body2 = limitPosts[1].bodyString
    #expect(body1.contains("ratioLimit=3.5"))
    #expect(body1.contains("seedingTimeLimit=1440"))
    #expect(body1.contains("inactiveSeedingTimeLimit=60"))
    #expect(body2.contains("seedingTimeLimit=2880"))
    #expect(body2.contains("inactiveSeedingTimeLimit=120"))
  }

  @Test("IPv6 profile sends bracketed Origin and Referer headers")
  func testIPv6OriginHeaderBracketing() async throws {
    let headerBox = LockedHeaderCapture()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      headerBox.record(
        origin: request.value(forHTTPHeaderField: "Origin"),
        referer: request.value(forHTTPHeaderField: "Referer")
      )
      return makeQBitJSONResponse(url: url, json: #"{"rid":1,"full_update":true,"torrents":{}}"#)
    }
    let ipv6Profile = ServerProfile(
      name: "IPv6 qB",
      host: "::1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(profile: ipv6Profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(headerBox.origin == "http://[::1]:8080")
    #expect(headerBox.referer == "http://[::1]:8080")
  }

  @Test("Active tracker error surfacing, peer counts, and synthetic tracker URL resolution")
  func testTrackerErrorSurfacingPeersAndSyntheticID() async throws {
    let hash = String(repeating: "c", count: 40)
    let id = TorrentID(hash)
    let trackerStatus = 4
    let trackerMsg = "Unregistered torrent"

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash)": {
                  "name": "ErrTest",
                  "state": "stalledUP",
                  "size": 100,
                  "tracker": "",
                  "trackers_count": 1,
                  "num_seeds": 7,
                  "num_leechs": 2
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"save_path":"/downloads","piece_size":16384,"pieces_num":10}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"url":"** [DHT] **","status":0,"tier":-1,"msg":"DHT is disabled"},
              {"url":"https://first.example.org/announce","status":2,"tier":0,"msg":""},
              {"url":"https://second.example.org/announce","status":\(trackerStatus),
               "tier":1,"msg":"\(trackerMsg)"}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let delta = try await backend.getTorrentDelta(target: .all)
    let torrent = try #require(delta.torrents.first)
    #expect(torrent.error == 2)
    #expect(torrent.errorString == "Unregistered torrent")
    #expect(torrent.peersSendingToUs == 7)
    #expect(torrent.peersGettingFromUs == 2)

    // Verify synthetic ID from uninspected sync/maindata resolves exact URL (second tracker).
    let pathPasskey = String(repeating: "a1", count: 16)
    let primaryURL = "https://second.example.org/\(pathPasskey)\u{00A0}"
    let uninspectedTransport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash)": {
                  "name": "Uninspected",
                  "state": "stalledUP",
                  "size": 100,
                  "tracker": "\(primaryURL)"
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"save_path":"/downloads","piece_size":16384,"pieces_num":10}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"url":"https://first.example.org/announce","status":1,"tier":0,"msg":""},
              {"url":"\(primaryURL)","status":3,"tier":1,"msg":""}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let profile = makeQBitProfile(username: "", password: "")
    let uninspectedBackend = QBittorrentBackend(
      profile: profile,
      transport: uninspectedTransport
    )
    let uninspectedDelta = try await uninspectedBackend.getTorrentDelta(target: .all)
    let synthetic = try #require(uninspectedDelta.torrents.first?.trackerStats.first)
    #expect(synthetic.announce == primaryURL)
    #expect(synthetic.redactedAnnounceURL == "https://second.example.org/REDACTED")
    let torrents = uninspectedDelta.torrents
    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: nil, torrents: torrents)
    for format in SeedingExportFormat.allCases {
      let data = try SeedingReportExporter.exportData(
        scope: .torrentInventory,
        format: format,
        snapshot: snapshot,
        torrents: torrents,
        profile: profile
      )
      let inventory = String(decoding: data, as: UTF8.self)
      #expect(inventory.contains("REDACTED"))
      #expect(!inventory.contains(pathPasskey))
    }

    try await uninspectedBackend.setTorrentTrackers(
      ids: [id],
      update: TorrentTrackerUpdate(trackerRemove: [synthetic.id])
    )
    let removeReq = try #require(
      uninspectedTransport.requests().first { $0.path.hasSuffix("/torrents/removeTrackers") }
    )
    let removeBody = removeReq.bodyString
    #expect(removeBody.contains("second.example.org%2F\(pathPasskey)%C2%A0"))
    #expect(!removeBody.contains("first.example.org"))

    // Status 1 / 3 should not report an error or hasAnnounced == true.
    let inspected = try await uninspectedBackend.getTorrents(
      ids: [id],
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    let inspectedTorrent = try #require(inspected.first)
    #expect(inspectedTorrent.error == 0)
    #expect(inspectedTorrent.trackerStats.allSatisfy { !$0.hasAnnounced })
  }

  @Test(
    "addTorrent with filesUnwanted uploads paused first and pure v2 TorrentFileParser uses SHA-256")
  func testFilesUnwantedPauseOrderAndPureV2Hash() async throws {
    // Pure v2 .torrent: d4:infod12:meta versioni2e4:name2:v212:piece lengthi16384eee
    let infoV2 = Data("d12:meta versioni2e4:name2:v212:piece lengthi16384ee".utf8)
    var v2Bytes = Data("d4:info".utf8)
    v2Bytes.append(infoV2)
    v2Bytes.append(Data("e".utf8))
    let parsedV2 = try TorrentFileParser.parse(data: v2Bytes)
    let v2Hash = try #require(parsedV2.infoHash)
    #expect(v2Hash.count == 64)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"index":0,"name":"test","size":10,"progress":0,"priority":1}]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let infoV1 = Data(
      "d6:lengthi10e4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e".utf8
    )
    var v1Bytes = Data("d4:info".utf8)
    v1Bytes.append(infoV1)
    v1Bytes.append(Data("e".utf8))
    _ = try await backend.addTorrent(
      metainfoBase64: v1Bytes.base64EncodedString(),
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [0]
    )

    let paths = transport.requests().map(\.path)
    let addIdx = try #require(paths.firstIndex { $0.hasSuffix("/torrents/add") })
    let prioIdx = try #require(paths.firstIndex { $0.hasSuffix("/torrents/filePrio") })
    let startIdx = try #require(paths.firstIndex { $0.hasSuffix("/torrents/start") })
    #expect(addIdx < prioIdx)
    #expect(prioIdx < startIdx)
  }

  @Test("Localhost auth-bypass logs in once and concurrent 403s coalesce single-flight")
  func testLocalhostBypassAndConcurrent403Coalescing() async throws {
    let loginCount = LockedCounter()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        loginCount.increment()
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/transfer/info") {
        if loginCount.value < 2 {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        return makeQBitJSONResponse(url: url, json: #"{"dl_info_speed":1,"up_info_speed":2}"#)
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "admin", password: "secret"),
      transport: transport
    )
    // First call logs in once (localhost bypass: 200 Ok. without Set-Cookie), gets 403 ->
    // re-logs in once.
    _ = try await backend.portTest()
    let loginsAfterFirst = loginCount.value
    // Second call must reuse authenticatedEpoch without calling auth/login again.
    _ = try await backend.portTest()
    #expect(loginCount.value == loginsAfterFirst)
    #expect(loginCount.value == 2)
    #expect(await backend.sessionSyncState.rotationCount == 1)
  }

  @Test("setTorrentBandwidth validation, setFilesPriority dto.index, and empty start/stop no-op")
  func testBandwidthValidationFilePriorityAndEmptyStartStop() async throws {
    let hash = String(repeating: "d", count: 40)
    let id = TorrentID(hash)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"index":10,"name":"skip.bin","size":100,"progress":0.0,"priority":0},
              {"index":12,"name":"keep.bin","size":200,"progress":0.5,"priority":1}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    try await backend.startTorrents(ids: [])
    try await backend.stopTorrents(ids: [])
    #expect(transport.requests().isEmpty)

    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentBandwidth(
        ids: [id],
        update: TorrentBandwidthUpdate(downloadLimited: true, downloadLimit: nil)
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentBandwidth(
        ids: [id],
        update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: nil)
      )
    }
    #expect(transport.requests().isEmpty)

    try await backend.setFilesPriority(torrentID: id, fileIndices: [0, 1], priority: .high)
    let prioReq = try #require(
      transport.requests().first { $0.path.hasSuffix("/torrents/filePrio") }
    )
    let prioBody = prioReq.bodyString
    #expect(prioBody.contains("id=12"))
    #expect(!prioBody.contains("id=10"))
  }

  @Test("addTorrent pure v2 64-char 404 fallback returns 40-char truncated id and hashString")
  func testPureV2AddTorrentTruncatedFallbackResult() async throws {
    let infoV2 = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineed6:lengthi10e4:pathl6:f1.binee"
        + "d6:lengthi10e4:pathl6:f2.bineee"
        + "12:meta versioni2e4:name2:v212:piece lengthi16384ee").utf8
    )
    var v2Bytes = Data("d4:info".utf8)
    v2Bytes.append(infoV2)
    v2Bytes.append(Data("e".utf8))
    let parsedV2 = try TorrentFileParser.parse(data: v2Bytes)
    let fullV2Hash = try #require(parsedV2.infoHash)
    let truncatedHash = String(fullV2Hash.prefix(40))

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1},
              {"index":1,"name":"f1.bin","size":10,"progress":0,"priority":1},
              {"index":2,"name":"f2.bin","size":10,"progress":0,"priority":1}
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        if body.contains("hash=\(fullV2Hash)") {
          return (Data("Not Found".utf8), makeQBitHTTPResponse(url: url, statusCode: 404))
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let result = try await backend.addTorrent(
      metainfoBase64: v2Bytes.base64EncodedString(),
      downloadDir: nil,
      paused: false,
      labels: [],
      filesUnwanted: [0]
    )
    #expect(result.id == TorrentID(truncatedHash))
    #expect(result.hashString == truncatedHash)
  }

  @Test("Concurrent 403 re-auth follower recovers when login leader is cancelled")
  func testConcurrent403LeaderCancellationRecovery() async throws {
    let gate = QBitAsyncGate()
    let loginAttempt = LockedCounter()
    let dataCallCount = LockedCounter()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        let attempt = loginAttempt.incrementAndGet()
        if attempt == 2 {
          // Hold the 403 re-auth leader until cancelled.
          await gate.signalEnteredAndWait()
          try Task.checkCancellation()
        }
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=sid-\(attempt); Path=/"]
          )
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        let call = dataCallCount.incrementAndGet()
        if cookie == "SID=sid-1" && call >= 2 {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        return makeQBitJSONResponse(url: url, json: #"{"dl_info_speed":1,"up_info_speed":2}"#)
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "admin", password: "secret"),
      transport: transport
    )
    // Initial login gets SID=sid-1.
    _ = try await backend.portTest()

    let leaderTask = Task {
      try await backend.portTest()
    }
    await gate.waitUntilEntered()

    // Start follower while leader is blocked in 403 re-auth login.
    let followerTask = Task {
      try await backend.portTest()
    }
    try await Task.sleep(nanoseconds: 20_000_000)

    leaderTask.cancel()
    await gate.open()

    let followerResult = try await followerTask.value
    #expect(!followerResult)
    #expect(loginAttempt.value >= 3)
  }

  @Test("qBittorrent fleet telemetry and summaries avoid sync/maindata and honor timeout")
  func qBittorrentFleetTelemetryAndSummaries() async throws {
    let hash1 = "111122223333444455556666777788889999aaaa"
    let hash2 = "bbbbccccddddeeeeffff00001111222233334444"
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let path = url.path
      if path.hasSuffix("/transfer/info") {
        let json = """
          {
            "dl_info_speed": 2048,
            "up_info_speed": 4096,
            "dl_info_data": 100000,
            "up_info_data": 200000,
            "connection_status": "connected"
          }
          """
        return makeQBitJSONResponse(url: url, json: json)
      }
      if path.hasSuffix("/torrents/info") {
        let json = """
          [
            {
              "hash": "\(hash1)",
              "name": "Debian ISO",
              "state": "uploading",
              "progress": 1.0,
              "size": 1073741824,
              "dlspeed": 0,
              "upspeed": 4096,
              "tracker": "https://tracker.alpha.org/announce?passkey=secretkey99",
              "tags": "linux, iso"
            },
            {
              "hash": "\(hash2)",
              "name": "Broken Release",
              "state": "error",
              "progress": 0.5,
              "size": 536870912,
              "dlspeed": 0,
              "upspeed": 0,
              "tracker": "[DHT]",
              "tags": "movies"
            }
          ]
          """
        return makeQBitJSONResponse(url: url, json: json)
      }
      Issue.record("Unexpected qBittorrent endpoint: \(path)")
      return makeQBitJSONResponse(url: url, statusCode: 500, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let summaries = try await backend.getFleetTorrentSummaries(timeout: 4.5)
    #expect(summaries.count == 2)
    #expect(summaries[0].primaryTrackerHost == "tracker.alpha.org")
    #expect(summaries[0].labels == ["linux", "iso"])
    #expect(summaries[1].primaryTrackerHost == nil)
    #expect(summaries[1].allTrackerHosts.isEmpty)
    #expect(summaries[1].hasError)

    let telemetry = try await backend.getFleetTelemetry(timeout: 6.25)
    #expect(telemetry.stats.downloadSpeed == 2048)
    #expect(telemetry.stats.uploadSpeed == 4096)
    #expect(telemetry.stats.torrentCount == 2)
    #expect(telemetry.summaries.count == 2)

    let requests = transport.requests()
    #expect(!requests.contains { $0.path.hasSuffix("/sync/maindata") })
    #expect(requests.contains { $0.path.hasSuffix("/torrents/info") && $0.timeoutInterval == 4.5 })
    #expect(requests.contains { $0.path.hasSuffix("/torrents/info") && $0.timeoutInterval == 6.25 })
    #expect(requests.contains { $0.path.hasSuffix("/transfer/info") && $0.timeoutInterval == 6.25 })
  }

  @Test("getFreeSpace fetches uncached maindata and reuses cached free space")
  func getFreeSpaceCachesResult() async throws {
    let maindataCount = LockedIntBox()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeQBitJSONResponse(url: url, json: #"{"save_path":"/downloads"}"#)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(url: url, json: "{}")
      }
      if url.path.hasSuffix("/sync/maindata") {
        maindataCount.increment()
        return makeQBitJSONResponse(
          url: url,
          json: #"{"rid":1,"full_update":true,"server_state":{"free_space_on_disk":987654321}}"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let uncached = try await backend.getFreeSpace(path: "/downloads")
    #expect(uncached.sizeBytes == 987_654_321)
    #expect(maindataCount.value == 1)

    _ = try await backend.getTorrentDelta(target: .all)
    let firstCached = try await backend.getFreeSpace(path: "/downloads")
    let secondCached = try await backend.getFreeSpace(path: "/downloads")
    #expect(firstCached.sizeBytes == 987_654_321)
    #expect(secondCached.sizeBytes == 987_654_321)
    #expect(maindataCount.value == 2)
  }

  @Test("getTorrentFileLists handles empty ids and maps non-empty file DTOs")
  func getTorrentFileListsBehavior() async throws {
    let hash = String(repeating: "a", count: 40)
    let id = TorrentID(hash)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"index":0,"name":"iso/ubuntu.iso","size":2048,"progress":0.5,"priority":1},
              {"index":1,"name":"iso/README.txt","size":128,"progress":1.0,"priority":0}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let emptyResult = try await backend.getTorrentFileLists(ids: [])
    #expect(emptyResult.isEmpty)
    #expect(transport.requests().isEmpty)

    let mapped = try await backend.getTorrentFileLists(ids: [id])
    let files = try #require(mapped[id])
    #expect(files.count == 2)
    #expect(files[0].name == "iso/ubuntu.iso")
    #expect(files[0].length == 2048)
    #expect(files[0].bytesCompleted == 1024)
    #expect(files[1].name == "iso/README.txt")
    #expect(files[1].bytesCompleted == 128)
  }

  @Test("verifyTorrents, reannounceTorrents, and removeTorrents handle empty ids and evict caches")
  func verifyReannounceAndRemoveEviction() async throws {
    let hash1 = String(repeating: "b", count: 40)
    let hash2 = String(repeating: "c", count: 40)
    let id1 = TorrentID(hash1)
    let id2 = TorrentID(hash2)
    let infoFetches = LockedIntBox()
    let deletedFirst = LockedFlag()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/delete") {
        deletedFirst.set(true)
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/info") {
        infoFetches.increment()
        if deletedFirst.value {
          return makeQBitJSONResponse(
            url: url,
            json:
              #"[{"hash":"\#(hash2)","name":"Two","state":"uploading","progress":1.0,"size":100}]"#
          )
        }
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"hash":"\(hash1)","name":"One","state":"uploading","progress":1.0,"size":100},
              {"hash":"\(hash2)","name":"Two","state":"uploading","progress":1.0,"size":100}
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(url: url, json: "{}")
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash1)": {"name":"One","state":"uploading","progress":1.0,"size":100},
                "\(hash2)": {"name":"Two","state":"uploading","progress":1.0,"size":100}
              },
              "server_state": {"dl_info_speed": 0, "up_info_speed": 0}
            }
            """
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"connection_status":"connected"}"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    try await backend.verifyTorrents(ids: [])
    try await backend.reannounceTorrents(ids: [])
    try await backend.removeTorrents(ids: [], deleteLocalData: true)
    #expect(transport.requests().isEmpty)

    _ = try await backend.getTorrentDelta(target: .all)
    _ = try await backend.getTorrents(ids: [id1, id2])
    #expect(infoFetches.value == 0)

    try await backend.verifyTorrents(ids: [id1, id2])
    try await backend.reannounceTorrents(ids: [id1, id2])
    try await backend.removeTorrents(ids: [id1], deleteLocalData: true)

    let statsAfter = try await backend.getSessionStats()
    #expect(statsAfter.torrentCount == 1)

    let remaining = try await backend.getTorrents(ids: [id1, id2])
    #expect(infoFetches.value == 1)
    #expect(remaining.map(\.id) == [id2])

    let paths = transport.requests().map(\.path)
    #expect(paths.contains { $0.hasSuffix("/torrents/recheck") })
    #expect(paths.contains { $0.hasSuffix("/torrents/reannounce") })
    #expect(paths.contains { $0.hasSuffix("/torrents/delete") })
  }

  @Test("setFilesPriority, setFilesWanted, and setFilesWantedWithRetry validate and retry 404")
  func filePriorityWantedAndRetry() async throws {
    let hash = String(repeating: "d", count: 40)
    let id = TorrentID(hash)
    let filePrioAttempts = LockedIntBox()
    let failAllAttempts = LockedFlag()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1},
              {"index":1,"name":"f1.bin","size":10,"progress":0,"priority":1},
              {"index":2,"name":"f2.bin","size":10,"progress":0,"priority":1}
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        let attempt = filePrioAttempts.increment()
        if failAllAttempts.value || attempt <= 2 {
          return (Data("Not Found".utf8), makeQBitHTTPResponse(url: url, statusCode: 404))
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setFilesPriority(torrentID: id, fileIndices: [], priority: .high)
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setFilesWanted(torrentID: id, fileIndices: [], wanted: true)
    }

    // Minimal valid bencoded .torrent with three files matching the mock /torrents/files list.
    let infoDict = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineed6:lengthi10e4:pathl6:f1.binee"
        + "d6:lengthi10e4:pathl6:f2.bineee"
        + "4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e").utf8
    )
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))

    // Retries 404 twice and succeeds on attempt 3
    let added = try await backend.addTorrent(
      metainfoBase64: torrentBytes.base64EncodedString(),
      downloadDir: "/downloads",
      paused: false,
      labels: [],
      filesUnwanted: [0]
    )
    #expect(added.name == "test")
    #expect(filePrioAttempts.value == 3)

    // Priority & wanted mapping
    try await backend.setFilesPriority(torrentID: id, fileIndices: [0], priority: .high)
    try await backend.setFilesPriority(torrentID: id, fileIndices: [1], priority: .normal)
    try await backend.setFilesPriority(torrentID: id, fileIndices: [2], priority: .low)
    try await backend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: true)
    try await backend.setFilesWanted(torrentID: id, fileIndices: [1], wanted: false)

    let prioBodies = transport.requests()
      .map(\.bodyString)
      .filter { $0.contains("priority=") }
    #expect(prioBodies.contains { $0.contains("priority=6") })
    #expect(prioBodies.contains { $0.contains("priority=1") })
    #expect(prioBodies.contains { $0.contains("priority=0") })

    // 3 consecutive 404s fail closed with .addedTorrentFileSelectionFailed keeping torrent stopped
    failAllAttempts.set(true)
    do {
      _ = try await backend.addTorrent(
        metainfoBase64: torrentBytes.base64EncodedString(),
        downloadDir: "/downloads",
        paused: false,
        labels: [],
        filesUnwanted: [0]
      )
      Issue.record("Expected partial-success error after exhausting retries")
    } catch TransmissionRPCError.addedTorrentFileSelectionFailed(let name, let detail) {
      #expect(name == "test")
      #expect(detail.contains("404"))
    }
  }

  @Test("setTorrentSeedingLimits, setLocation, setTorrentBandwidth, and moveTorrentQueue")
  func seedingLimitsLocationBandwidthAndQueue() async throws {
    let hash = String(repeating: "e", count: 40)
    let id = TorrentID(hash)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    // Validation errors
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentSeedingLimits(
        ids: [],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .unlimited)
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setLocation(ids: [id], location: "   ", move: true)
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentBandwidth(
        ids: [id],
        update: TorrentBandwidthUpdate(downloadLimit: -1)
      )
    }

    // No-op on empty updates
    try await backend.setTorrentSeedingLimits(ids: [id], update: TorrentSeedingLimitsUpdate())
    try await backend.setTorrentBandwidth(ids: [id], update: TorrentBandwidthUpdate())
    #expect(transport.requests().isEmpty)

    // Seeding limits modes
    try await backend.setTorrentSeedingLimits(
      ids: [id],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .global, seedIdleMode: .unlimited)
    )
    try await backend.setTorrentSeedingLimits(
      ids: [id],
      update: TorrentSeedingLimitsUpdate(
        seedRatioMode: .single,
        seedRatioLimit: 2.5,
        seedIdleMode: .single,
        seedIdleLimit: 45
      )
    )

    // Location
    try await backend.setLocation(ids: [id], location: "  /data/movies  ", move: true)

    // Bandwidth
    try await backend.setTorrentBandwidth(
      ids: [id],
      update: TorrentBandwidthUpdate(downloadLimited: false, uploadLimited: false)
    )
    try await backend.setTorrentBandwidth(
      ids: [id],
      update: TorrentBandwidthUpdate(
        downloadLimited: true,
        downloadLimit: 100,
        uploadLimited: true,
        uploadLimit: 50
      )
    )
    try await backend.setTorrentBandwidth(
      ids: [id],
      update: TorrentBandwidthUpdate(downloadLimit: 200, uploadLimit: 80)
    )

    // Queue actions
    try await backend.moveTorrentQueue(ids: [id], action: .moveToTop)
    try await backend.moveTorrentQueue(ids: [id], action: .moveUp)
    try await backend.moveTorrentQueue(ids: [id], action: .moveDown)
    try await backend.moveTorrentQueue(ids: [id], action: .moveToBottom)

    let paths = transport.requests().map(\.path)
    #expect(paths.contains { $0.hasSuffix("/torrents/setShareLimits") })
    #expect(paths.contains { $0.hasSuffix("/torrents/setLocation") })
    #expect(paths.contains { $0.hasSuffix("/torrents/setDownloadLimit") })
    #expect(paths.contains { $0.hasSuffix("/torrents/setUploadLimit") })
    #expect(paths.contains { $0.hasSuffix("/torrents/topPrio") })
    #expect(paths.contains { $0.hasSuffix("/torrents/increasePrio") })
    #expect(paths.contains { $0.hasSuffix("/torrents/decreasePrio") })
    #expect(paths.contains { $0.hasSuffix("/torrents/bottomPrio") })
  }

  @Test("updateTorrentTrackers validates inputs and delegates fallback mutations")
  func updateTorrentTrackersBehavior() async throws {
    let hash = String(repeating: "f", count: 40)
    let id = TorrentID(hash)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    await #expect(throws: TransmissionRPCError.self) {
      try await backend.updateTorrentTrackers(
        ids: [],
        trackerList: nil,
        fallbackUpdate: TorrentTrackerUpdate(),
        preferTrackerList: false
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.updateTorrentTrackers(
        ids: [id],
        trackerList: "https://t.example.org/announce",
        fallbackUpdate: TorrentTrackerUpdate(),
        preferTrackerList: false
      )
    }

    try await backend.updateTorrentTrackers(
      ids: [id],
      trackerList: nil,
      fallbackUpdate: TorrentTrackerUpdate(),
      preferTrackerList: false
    )
    #expect(transport.requests().isEmpty)

    try await backend.updateTorrentTrackers(
      ids: [id],
      trackerList: nil,
      fallbackUpdate: TorrentTrackerUpdate(trackerAdd: ["https://added.example.org/announce"]),
      preferTrackerList: false
    )
    #expect(transport.requests().map(\.path).contains { $0.hasSuffix("/torrents/addTrackers") })
  }

  @Test("addTorrent handles invalid inputs, Fails. response, and v4 paused=true")
  func addTorrentErrorsAndV4Paused() async throws {
    let hash = String(repeating: "2", count: 40)
    let returnFails = LockedFlag()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.9.3".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/add") {
        let body = returnFails.value ? "Fails." : "Ok."
        return (Data(body.utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.addTorrent(
        metainfoBase64: "!!!not-base64!!!",
        downloadDir: "/downloads",
        paused: true,
        labels: [],
        filesUnwanted: []
      )
    }
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.addTorrent(
        filenameOrMagnet: "   ",
        downloadDir: "/downloads",
        paused: true,
        labels: []
      )
    }

    let infoDict = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineee"
        + "4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e").utf8
    )
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))

    // v4 server uses paused=true
    _ = try await backend.addTorrent(
      metainfoBase64: torrentBytes.base64EncodedString(),
      downloadDir: "/downloads",
      paused: true,
      labels: [],
      filesUnwanted: []
    )
    _ = try await backend.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:\(hash)&dn=V4",
      downloadDir: "/downloads",
      paused: true,
      labels: []
    )
    let addBodies = transport.requests().map(\.bodyString)
    #expect(addBodies.contains { $0.contains("name=\"paused\"") || $0.contains("paused=true") })

    // "Fails." body throws .rpcError(result: "Fails.")
    returnFails.set(true)
    do {
      _ = try await backend.addTorrent(
        filenameOrMagnet: "magnet:?xt=urn:btih:\(hash)&dn=Fail",
        downloadDir: "/downloads",
        paused: false,
        labels: []
      )
      Issue.record("Expected rpcError for Fails. body")
    } catch TransmissionRPCError.rpcError(let result) {
      #expect(result == "Fails.")
    }
  }

  @Test("executeLogin handles 401/403/500, localhost bypass, missing SID, and profileChanged")
  func executeLoginEdgePaths() async throws {
    let statusCodeBox = LockedIntBox(401)
    let bodyBox = LockedString("Fails.")
    let includeCookie = LockedFlag()

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        var headers: [String: String] = [:]
        if includeCookie.value {
          headers["Set-Cookie"] = "SID=valid-sid; path=/"
        }
        return (
          Data(bodyBox.value.utf8),
          makeQBitHTTPResponse(url: url, statusCode: statusCodeBox.value, headers: headers)
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"connection_status":"firewalled"}"#
        )
      }
      return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(profile: makeQBitProfile(), transport: transport)

    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await backend.getSessionStats()
    }

    statusCodeBox.set(403)
    await #expect(throws: TransmissionRPCError.forbidden) {
      _ = try await backend.getSessionStats()
    }

    statusCodeBox.set(500)
    do {
      _ = try await backend.getSessionStats()
      Issue.record("Expected httpError(500)")
    } catch TransmissionRPCError.httpError(let code, _) {
      #expect(code == 500)
    }

    // Unexpected 200 without SID
    statusCodeBox.set(200)
    bodyBox.set("Unexpected")
    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await backend.getSessionStats()
    }

    // Localhost auth bypass (200 + "Ok." without SID)
    bodyBox.set("Ok.")
    let loginCountBeforeBypass = transport.requests().count { $0.path.hasSuffix("/auth/login") }
    let localBackend = QBittorrentBackend(
      profile: makeQBitProfile(),
      transport: transport
    )
    let versionResult = try await localBackend.portTest()
    #expect(versionResult == false)
    let loginCountAfterBypass = transport.requests().count { $0.path.hasSuffix("/auth/login") }
    #expect(loginCountAfterBypass == loginCountBeforeBypass + 1)
    let transferReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/transfer/info") }
    )
    #expect(transferReq.cookieHeader == nil)
    let cookieHeaders = transport.requests().compactMap(\.cookieHeader)
    #expect(cookieHeaders.isEmpty)

    // Mid-login updateProfile throws .profileChanged
    let loginStarted = AsyncSignal()
    let releaseLogin = AsyncGate()
    let gatedTransport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        await loginStarted.signal()
        await releaseLogin.wait()
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=late-sid; path=/"]
          )
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let profile1 = makeQBitProfile(port: 8080)
    let profile2 = makeQBitProfile(port: 9090)
    let gatedBackend = QBittorrentBackend(profile: profile1, transport: gatedTransport)
    let task = Task {
      try await gatedBackend.getSessionStats()
    }
    await loginStarted.wait()
    await gatedBackend.updateProfile(profile2)
    await releaseLogin.open()
    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await task.value
    }
  }

  @Test("extractSessionCookie recognizes QBT_SID_<port>, legacy SID, and ignores unrelated cookies")
  func extractSessionCookieContract() throws {
    let directURL = try #require(URL(string: "http://127.0.0.1:8080/api/v2/auth/login"))
    let proxyURL = try #require(URL(string: "https://seedbox.example.com:443/qb/api/v2/auth/login"))

    let legacyResp = makeQBitHTTPResponse(
      url: directURL,
      statusCode: 200,
      headers: ["Set-Cookie": "SID=legacySample; HttpOnly; Path=/"]
    )
    #expect(
      QBittorrentBackend.extractSessionCookie(from: legacyResp)
        == QBittorrentBackend.SessionCookie(name: "SID", value: "legacySample")
    )
    #expect(QBittorrentBackend.extractSIDCookie(from: legacyResp) == "legacySample")

    let scopedResp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 200,
      headers: [
        "Set-Cookie": "SID=exact; Path=/qb/api/v2/auth/login,"
          + " SID=child; Path=/qb/api/v2/auth/login/"
      ]
    )
    #expect(QBittorrentBackend.extractSIDCookie(from: scopedResp) == "exact")

    let v52Resp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 204,
      headers: [
        "set-cookie":
          "QBT_SID_8080=wwyTQFAs/2jqVyWdkTDCBlcdBkm3H1FO==; HttpOnly; SameSite=Lax;"
          + " expires=Sun, 20-Dec-2099 04:21:37 GMT; path=/"
      ]
    )
    #expect(
      QBittorrentBackend.extractSessionCookie(from: v52Resp)
        == QBittorrentBackend.SessionCookie(
          name: "QBT_SID_8080",
          value: "wwyTQFAs/2jqVyWdkTDCBlcdBkm3H1FO=="
        )
    )
    #expect(
      QBittorrentBackend.extractSIDCookie(from: v52Resp)
        == "wwyTQFAs/2jqVyWdkTDCBlcdBkm3H1FO=="
    )

    // Unrelated and malformed cookie names are ignored.
    let unrelatedResp = makeQBitHTTPResponse(
      url: directURL,
      statusCode: 200,
      headers: [
        "Set-Cookie":
          "theme=dark; Path=/, QBT_SID_=bad; Path=/, QBT_SID_0=bad; Path=/,"
          + " QBT_SID_08080=bad; Path=/, QBT_SID_65536=bad; Path=/,"
          + " QBT_SID_abc=bad; Path=/, X_QBT_SID_8080=bad; Path=/, SID_extra=bad; Path=/"
      ]
    )
    #expect(QBittorrentBackend.extractSessionCookie(from: unrelatedResp) == nil)

    // Expired and empty-value cookies are ignored while valid QBT_SID_<port> wins over legacy SID.
    let mixedResp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 204,
      headers: [
        "Set-Cookie":
          "theme=dark; Path=/, SID=legacyVal; Path=/,"
          + " QBT_SID_9090=expiredVal; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/,"
          + " QBT_SID_8080=active52Val; HttpOnly; Path=/, cf_clearance=other; Path=/"
      ]
    )
    #expect(
      QBittorrentBackend.extractSessionCookie(from: mixedResp)
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "active52Val")
    )

    // Same-name clears and expirations revoke an earlier cookie in the same Set-Cookie header.
    let cleared52Resp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 200,
      headers: [
        "Set-Cookie":
          "QBT_SID_8080=oldVal; Path=/, QBT_SID_8080=; Max-Age=0; Path=/"
      ]
    )
    #expect(QBittorrentBackend.extractSessionCookie(from: cleared52Resp) == nil)

    let clearedLegacyResp = makeQBitHTTPResponse(
      url: directURL,
      statusCode: 200,
      headers: [
        "Set-Cookie":
          "SID=oldLegacy; Path=/, SID=dead; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Path=/"
      ]
    )
    #expect(QBittorrentBackend.extractSessionCookie(from: clearedLegacyResp) == nil)

    // A proxy's differently cased cookie cannot replace or revoke the daemon's cookie.
    for name in ["SID", "QBT_SID_8080"] {
      for proxyValue in ["proxy", "; Max-Age=0"] {
        let response = makeQBitHTTPResponse(
          url: proxyURL,
          statusCode: 200,
          headers: [
            "Set-Cookie": "\(name)=daemon; Path=/, \(name.lowercased())=\(proxyValue); Path=/"
          ]
        )
        #expect(
          QBittorrentBackend.extractSessionCookie(from: response)
            == QBittorrentBackend.SessionCookie(name: name, value: "daemon")
        )
      }
    }

    // Clear followed by a fresh value retains the fresh cookie.
    let clearThenSetResp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 204,
      headers: [
        "Set-Cookie":
          "QBT_SID_8080=; Max-Age=0; Path=/, QBT_SID_8080=freshVal; HttpOnly; Path=/"
      ]
    )
    #expect(
      QBittorrentBackend.extractSessionCookie(from: clearThenSetResp)
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "freshVal")
    )

    // Exact non-uppercase cookie name casing is preserved verbatim.
    let lowerNameResp = makeQBitHTTPResponse(
      url: proxyURL,
      statusCode: 204,
      headers: ["Set-Cookie": "qbt_sid_8080=lowerTok; HttpOnly; Path=/"]
    )
    #expect(
      QBittorrentBackend.extractSessionCookie(from: lowerNameResp)
        == QBittorrentBackend.SessionCookie(name: "qbt_sid_8080", value: "lowerTok")
    )
  }

  @Test("Session cookies must cover the whole API path on login and refresh")
  func sessionCookiePathIsolation() async throws {
    for name in ["SID", "QBT_SID_8080"] {
      let transport = MockQBitTransport { request, history in
        let url = try #require(request.url)
        if url.path.hasSuffix("/auth/login") {
          return makeQBitJSONResponse(
            url: url,
            json: "Ok.",
            headers: ["Set-Cookie": "\(name)=daemon; Path=/qb, \(name)=proxy; Path=/sso"]
          )
        }

        let cookie: String
        switch history.count {
        case 2: cookie = "\(name)=proxy; Path=/sso"
        case 3: cookie = "\(name)=partial; Path=/q"
        case 4: cookie = "\(name)=local; Path=/qb/api/v2/transfer"
        default: cookie = "\(name)=fresh; Path=/qb/api/v2/, \(name)=; Max-Age=0; Path=/sso"
        }
        return makeQBitJSONResponse(
          url: url,
          json: #"{"connection_status":"connected"}"#,
          headers: ["Set-Cookie": cookie]
        )
      }
      let profile = makeQBitProfile(rpcPath: "/qb/api/v2/")
      let backend = QBittorrentBackend(profile: profile, transport: transport)
      for _ in 0..<5 {
        _ = try await backend.portTest()
      }
      let sent = transport.requests().dropFirst().map(\.cookieHeader)
      let expected = Array(repeating: "\(name)=daemon", count: 4) + ["\(name)=fresh"]
      #expect(sent == expected)
    }
  }

  @Test("qBittorrent 5.2 login, proxy port mismatch, 403 rotation, and unrelated cookies")
  func qBittorrent52SessionReplayAndRotation() async throws {
    let loginCounter = LockedCounter()
    let expiredOnce = LockedFlag(true)
    let refreshedCookieIssued = LockedFlag(false)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        let count = loginCounter.incrementAndGet()
        let cookieName = (count == 1) ? "QBT_SID_8080" : "QBT_SID_8081"
        let token = "tok-\(count)+a/b=="
        return (
          Data(),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 204,
            headers: [
              "set-cookie":
                "theme=dark; Path=/, \(cookieName)=\(token); HttpOnly; SameSite=Lax; Path=/,"
                + " proxy_sticky=abc; Path=/"
            ]
          )
        )
      }

      let cookie = request.value(forHTTPHeaderField: "Cookie")
      let currentLogin = loginCounter.value
      let expectedCookie: String
      if currentLogin == 1 {
        expectedCookie = "QBT_SID_8080=tok-1+a/b=="
      } else if refreshedCookieIssued.value {
        expectedCookie = "QBT_SID_8081=tok-2-refreshed"
      } else {
        expectedCookie = "QBT_SID_8081=tok-2+a/b=="
      }

      if cookie != expectedCookie {
        return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
      }

      if url.path.hasSuffix("/transfer/info") {
        if expiredOnce.consumeIfTrue() {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        // The proxy can refresh its own SID without the daemon refreshing QBT_SID_8081.
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":4096,"up_info_speed":1024,"connection_status":"connected"}"#,
          headers: ["Set-Cookie": "SID=proxy; Path=/"]
        )
      }

      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }

      if url.path.hasSuffix("/app/version") {
        refreshedCookieIssued.set(true)
        return (
          Data("v5.2.2".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: [
              "Set-Cookie": "QBT_SID_8081=tok-2-refreshed; HttpOnly; Path=/"
            ]
          )
        )
      }

      if url.path.hasSuffix("/app/preferences") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        )
      }

      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }

      return makeQBitJSONResponse(url: url, json: "{}")
    }

    // Public reverse proxy on port 443 forwarding to internal qBittorrent on 8080 / 8081.
    let proxyProfile = makeQBitProfile(
      host: "seedbox.example.com",
      port: 443,
      rpcPath: "/qb",
      useHTTPS: true,
      username: "admin",
      password: "secret"
    )
    let backend = QBittorrentBackend(profile: proxyProfile, transport: transport)

    // Initial login gets QBT_SID_8080; first /transfer/info hits 403 and rotates to QBT_SID_8081.
    let stats = try await backend.getSessionStats()
    #expect(stats.downloadSpeed == 4096)
    #expect(loginCounter.value == 2)
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8081", value: "tok-2+a/b==")
    )
    #expect(await backend.sessionSyncState.rotationCount == 1)

    // Follow-up protected call replays QBT_SID_8081 exactly and never replays unrelated cookies.
    _ = try await backend.getSession()
    let nonLoginRequests = transport.requests().filter { !$0.path.hasSuffix("/auth/login") }
    #expect(!nonLoginRequests.isEmpty)
    for req in nonLoginRequests {
      let header = req.cookieHeader ?? ""
      #expect(!header.contains("theme="))
      #expect(!header.contains("proxy_sticky="))
      #expect(!header.hasPrefix("SID="))
    }
    // /app/version refreshed the session cookie in-place; follow-up replays the refreshed cookie.
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8081", value: "tok-2-refreshed")
    )
    let reachableAfterRefresh = try await backend.portTest()
    #expect(reachableAfterRefresh)
    let latestTransferReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/transfer/info") }
    )
    #expect(latestTransferReq.cookieHeader == "QBT_SID_8081=tok-2-refreshed")
    #expect(loginCounter.value == 2)
  }

  @Test("Concurrent 2xx cookie refresh prevents stale-200 regression and unnecessary 403 re-login")
  func concurrentCookieRefreshGuardsStale200AndStale403() async throws {
    let loginCounter = LockedCounter()
    let phase1Calls = LockedCounter()
    let phase2Calls = LockedCounter()
    let slow200Started = AsyncSignal()
    let releaseSlow200 = AsyncGate()
    let slow403Started = AsyncSignal()
    let releaseSlow403 = AsyncGate()
    let phaseFlag = LockedIntBox(1)

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        let count = loginCounter.incrementAndGet()
        return (
          Data(),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 204,
            headers: ["Set-Cookie": "QBT_SID_8080=C\(count); HttpOnly; Path=/"]
          )
        )
      }

      let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
      if url.path.hasSuffix("/transfer/info") {
        guard phaseFlag.value == 1 else {
          let call = phase2Calls.incrementAndGet()
          if call == 1 {
            // Slower request D started with C2, waits until C refreshes to C3, then gets 403.
            await slow403Started.signal()
            await releaseSlow403.wait()
            return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
          }
          if cookie == "QBT_SID_8080=C2" {
            // Faster request C refreshes cookie from C2 to C3.
            return (
              Data(#"{"dl_info_speed":2,"up_info_speed":2,"connection_status":"connected"}"#.utf8),
              makeQBitHTTPResponse(
                url: url,
                statusCode: 200,
                headers: ["Set-Cookie": "QBT_SID_8080=C3; HttpOnly; Path=/"]
              )
            )
          }
          if cookie == "QBT_SID_8080=C3" {
            // Retried request D replays C3 directly without re-login.
            return makeQBitJSONResponse(
              url: url,
              json: #"{"dl_info_speed":3,"up_info_speed":3,"connection_status":"connected"}"#
            )
          }
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        let call = phase1Calls.incrementAndGet()
        if call == 1 {
          // Initial call establishes C1 before starting concurrent race.
          return makeQBitJSONResponse(
            url: url,
            json: #"{"dl_info_speed":1,"up_info_speed":1,"connection_status":"connected"}"#
          )
        }
        if call == 2 {
          // Slower request B started with C1 and returns stale Set-Cookie C1 after A refreshes C2.
          await slow200Started.signal()
          await releaseSlow200.wait()
          return (
            Data(#"{"dl_info_speed":1,"up_info_speed":1,"connection_status":"connected"}"#.utf8),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 200,
              headers: ["Set-Cookie": "QBT_SID_8080=C1; HttpOnly; Path=/"]
            )
          )
        }
        // Faster request A refreshes cookie from C1 to C2.
        return (
          Data(#"{"dl_info_speed":1,"up_info_speed":1,"connection_status":"connected"}"#.utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "QBT_SID_8080=C2; HttpOnly; Path=/"]
          )
        )
      }

      return makeQBitJSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeQBitProfile(), transport: transport)
    _ = try await backend.portTest()
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "C1")
    )

    // Case 1: Slower B returns 200 + stale C1 after faster A refreshed to C2.
    let slowB = Task { try await backend.portTest() }
    await slow200Started.wait()
    let fastA = try await backend.portTest()
    #expect(fastA)
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "C2")
    )
    await releaseSlow200.open()
    _ = try await slowB.value
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "C2")
    )

    // Case 2: Slower D gets 403 for C2 after faster C refreshed to C3; retries with C3 directly.
    phaseFlag.set(2)
    let slowD = Task { try await backend.portTest() }
    await slow403Started.wait()
    let fastC = try await backend.portTest()
    #expect(fastC)
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "C3")
    )
    await releaseSlow403.open()
    let retriedD = try await slowD.value
    #expect(retriedD)
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "C3")
    )
    #expect(loginCounter.value == 1)
    #expect(await backend.sessionSyncState.rotationCount == 0)
  }

  @Test("Profile switching isolates QBT_SID_<port>, legacy SID, and auth-bypass sessions")
  func profileSwitchingSessionIsolation() async throws {
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      let host = url.host ?? ""

      if url.path.hasSuffix("/auth/login") {
        switch host {
        case "qbt52-a.local":
          return (
            Data(),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 204,
              headers: ["Set-Cookie": "QBT_SID_8080=token-a; HttpOnly; Path=/"]
            )
          )
        case "qbt52-b.local":
          return (
            Data("Ok.".utf8),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 200,
              headers: ["Set-Cookie": "QBT_SID_9090=token-b; HttpOnly; Path=/"]
            )
          )
        case "qbt51-legacy.local":
          return (
            Data("Ok.".utf8),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 200,
              headers: ["Set-Cookie": "SID=token-legacy; HttpOnly; Path=/"]
            )
          )
        case "qbt52-bypass.local":
          return (
            Data(),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 204,
              headers: ["Set-Cookie": "unrelated=ignored; Path=/"]
            )
          )
        default:
          return (Data("Fails.".utf8), makeQBitHTTPResponse(url: url, statusCode: 401))
        }
      }

      let cookie = request.value(forHTTPHeaderField: "Cookie")
      let expectedCookie: String?
      switch host {
      case "qbt52-a.local":
        expectedCookie = "QBT_SID_8080=token-a"
      case "qbt52-b.local":
        expectedCookie = "QBT_SID_9090=token-b"
      case "qbt51-legacy.local":
        expectedCookie = "SID=token-legacy"
      case "qbt52-bypass.local":
        expectedCookie = nil
      default:
        expectedCookie = "invalid"
      }

      if cookie != expectedCookie {
        return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
      }

      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }

      return makeQBitJSONResponse(
        url: url,
        json: #"{"dl_info_speed":100,"up_info_speed":200,"connection_status":"connected"}"#
      )
    }

    let profileA = makeQBitProfile(host: "qbt52-a.local", port: 443, useHTTPS: true)
    let profileB = makeQBitProfile(host: "qbt52-b.local", port: 8443, useHTTPS: true)
    let profileLegacy = makeQBitProfile(host: "qbt51-legacy.local", port: 8080)
    let profileBypass = makeQBitProfile(host: "qbt52-bypass.local", port: 8080)

    let backend = QBittorrentBackend(profile: profileA, transport: transport)
    _ = try await backend.getSessionStats()
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_8080", value: "token-a")
    )

    await backend.updateProfile(profileB)
    #expect(await backend.activeSessionCookie == nil)
    _ = try await backend.getSessionStats()
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "QBT_SID_9090", value: "token-b")
    )

    await backend.updateProfile(profileLegacy)
    #expect(await backend.activeSessionCookie == nil)
    _ = try await backend.getSessionStats()
    #expect(
      await backend.activeSessionCookie
        == QBittorrentBackend.SessionCookie(name: "SID", value: "token-legacy")
    )

    await backend.updateProfile(profileBypass)
    #expect(await backend.activeSessionCookie == nil)
    _ = try await backend.getSessionStats()
    #expect(await backend.activeSessionCookie == nil)

    let bypassTransfer = try #require(
      transport.requests().last { $0.path.hasSuffix("/transfer/info") }
    )
    #expect(bypassTransfer.cookieHeader == nil)
  }

  @Test("SensitiveTextRedactor and DiagnosticsSanitizer redact QBT_SID_<port> tokens")
  func qbtPortQualifiedSIDRedaction() {
    let secretA = "wwyTQFAs/2jqVyWdkTDCBlcdBkm3H1FO=="
    let secretB = "rot+9876/abcXYZ="

    let rawLines = [
      "Cookie: QBT_SID_8080=\(secretA); path=/",
      "Cookie:QBT_SID_8080=\(secretA)",
      "Cookie=QBT_SID_8080=\(secretA)",
      "Set-Cookie=QBT_SID_18952=\(secretB); HttpOnly",
      "Set-Cookie: QBT_SID_18952=\(secretB); HttpOnly; SameSite=Lax; path=/",
      "Set-Cookie: theme=dark; Path=/, QBT_SID_8080=\(secretA); HttpOnly; Path=/",
      "{\"QBT_SID_8080\":\"\(secretA)\"}",
      "{\"Cookie\":\"QBT_SID_8080=\(secretA); theme=dark\"}",
      "{\"Set-Cookie\":\"QBT_SID_18952=\(secretB); HttpOnly; Path=/\"}",
      "{'Cookie':'QBT_SID_8080=\(secretA)'}",
      "https://seedbox.example.com/api/v2/app/version?QBT_SID_8080=\(secretA)",
    ]

    for raw in rawLines {
      let redacted = SensitiveTextRedactor.redactSensitiveText(raw)
      #expect(!redacted.contains(secretA))
      #expect(!redacted.contains(secretB))
      #expect(redacted.contains("REDACTED"))

      let sanitized = DiagnosticsSanitizer.sanitizeSingleLine(raw)
      #expect(!sanitized.contains(secretA))
      #expect(!sanitized.contains(secretB))
    }

    for header in ["Cookie: ", "Cookie=", "Set-Cookie="] {
      let rpcError = TransmissionRPCError.httpError(
        statusCode: 500,
        message: "Upstream echoed \(header)QBT_SID_8080=\(secretA)"
      )
      let desc = rpcError.errorDescription ?? ""
      #expect(!desc.contains(secretA))
      #expect(desc.contains("\(header)QBT_SID_8080=REDACTED"))
    }
  }

  @Test(
    "Tracker selection preserves the exact announce URL bytes",
    arguments: [
      (
        "caf\u{00E9}/announce", "cafe\u{0301}/announce", "caf%C3%A9%2Fannounce",
        "cafe%CC%81%2Fannounce"
      ),
      ("announce\u{00A0}", "announce", "announce%C2%A0", "announce"),
    ]
  )
  func testTrackerURLByteIdentity(
    firstPath: String, selectedPath: String, firstEncoded: String, selectedEncoded: String
  ) async throws {
    let firstURL = "https://tracker.example.org/\(firstPath)"
    let selectedURL = "https://tracker.example.org/\(selectedPath)"
    let selected = TrackerStat(id: 1, announce: selectedURL)
    let remove = try TrackerListBuilder.planRemove(
      trackerID: 1, expectedAnnounce: selectedURL, from: [selected]
    )
    let staleError = TransmissionRPCError.invalidArgument(
      L10n.string("Tracker is no longer available on this torrent.")
    )
    #expect(throws: staleError) {
      try TrackerListBuilder.planRemove(trackerID: 1, expectedAnnounce: firstURL, from: [selected])
    }

    let rows = LockedString(#"[{"url":"\#(firstURL)"},{"url":"\#(selectedURL)"}]"#)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: rows.value)
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let ids = [TorrentID(String(repeating: "c", count: 40))]
    try await backend.setTorrentTrackers(ids: ids, update: remove.legacyUpdate)
    let post = try #require(transport.requests().last { $0.path.hasSuffix("/removeTrackers") })
    let urlPrefix = "https%3A%2F%2Ftracker.example.org%2F"
    #expect(post.bodyString.hasSuffix("&urls=\(urlPrefix)\(selectedEncoded)"))

    let both = TorrentTrackerUpdate(
      trackerRemove: [0, 1],
      expectedTrackerRemoveURLs: [0: firstURL, 1: selectedURL]
    )
    try await backend.setTorrentTrackers(ids: ids, update: both)
    let combined = try #require(transport.requests().last { $0.path.hasSuffix("/removeTrackers") })
    let expectedURLs = "\(urlPrefix)\(firstEncoded)%7C\(urlPrefix)\(selectedEncoded)"
    #expect(combined.bodyString.hasSuffix("&urls=\(expectedURLs)"))

    rows.set(#"[{"url":"\#(firstURL)"}]"#)
    let before = transport.requests().count
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(ids: ids, update: remove.legacyUpdate)
    }
    #expect(!transport.requests().dropFirst(before).contains { $0.method == "POST" })
  }

  @Test("setTorrentTrackers resolves by expected URL across unchanged, reordered, and removed rows")
  func testSetTorrentTrackersRevalidatesByExpectedURL() async throws {
    let hash = String(repeating: "c", count: 40)
    let id = TorrentID(hash)
    let urlA = "https://alpha.example.org/announce"
    let urlB = "https://beta.example.org/announce"
    let urlNew = "https://gamma.example.org/announce"

    func trackersJSON(_ urls: [String]) -> String {
      let items = urls.enumerated().map { idx, url in
        #"{"url":"\#(url)","status":2,"tier":\#(idx),"num_peers":1,"num_seeds":1,"num_leeches":0}"#
      }
      return "[\(items.joined(separator: ","))]"
    }

    let currentURLs = LockedString(trackersJSON([urlA, urlB]))
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: currentURLs.value)
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )

    let initialTrackers = [
      TrackerStat(id: 0, announce: urlA, scrape: "", host: "alpha.example.org", tier: 0),
      TrackerStat(id: 1, announce: urlB, scrape: "", host: "beta.example.org", tier: 1),
    ]
    let removePlanA = try TrackerListBuilder.planRemove(
      trackerID: 0,
      expectedAnnounce: urlA,
      from: initialTrackers
    )
    let replacePlanA = try TrackerListBuilder.planReplace(
      trackerID: 0,
      expectedAnnounce: urlA,
      newAnnounce: urlNew,
      in: initialTrackers
    )
    #expect(removePlanA.legacyUpdate.expectedTrackerRemoveURLs == [0: urlA])
    #expect(replacePlanA.legacyUpdate.trackerReplace?.first?.expectedAnnounce == urlA)

    // 1. Unchanged rows: removes A.
    try await backend.setTorrentTrackers(ids: [id], update: removePlanA.legacyUpdate)
    let firstRemoveBody =
      transport.requests().last { $0.path.hasSuffix("/torrents/removeTrackers") }?.bodyString ?? ""
    #expect(firstRemoveBody.contains("alpha.example.org"))
    #expect(!firstRemoveBody.contains("beta.example.org"))

    let staleError = TransmissionRPCError.invalidArgument(
      L10n.string("Tracker is no longer available on this torrent.")
    )

    // 2. Reordered rows [B, A]: selecting index 0 with expected URL A still removes/replaces A.
    currentURLs.set(trackersJSON([urlB, urlA]))
    let beforeReorderRemoveCount = transport.requests().count
    try await backend.setTorrentTrackers(ids: [id], update: removePlanA.legacyUpdate)
    let reorderRemovePosts = transport.requests().dropFirst(beforeReorderRemoveCount)
      .filter { $0.method == "POST" }
    #expect(reorderRemovePosts.count == 1)
    #expect(reorderRemovePosts[0].path.hasSuffix("/torrents/removeTrackers"))
    #expect(reorderRemovePosts[0].bodyString.contains("alpha.example.org"))
    #expect(!reorderRemovePosts[0].bodyString.contains("beta.example.org"))

    let beforeReorderCount = transport.requests().count
    try await backend.setTorrentTrackers(ids: [id], update: replacePlanA.legacyUpdate)
    let reorderPosts = transport.requests().dropFirst(beforeReorderCount)
      .filter { $0.method == "POST" }
    #expect(reorderPosts.count == 1)
    #expect(reorderPosts[0].path.hasSuffix("/torrents/editTracker"))
    let editBody = reorderPosts[0].bodyString
    #expect(editBody.contains("origUrl=https%3A%2F%2Falpha.example.org%2Fannounce"))
    #expect(editBody.contains("newUrl=https%3A%2F%2Fgamma.example.org%2Fannounce"))
    #expect(!editBody.contains("beta.example.org"))

    // 3. Removed A -> [B] (B shifted into index 0): remove & replace MUST fail with zero POSTs.
    currentURLs.set(trackersJSON([urlB]))
    let beforeRemovedCount = transport.requests().count
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(ids: [id], update: removePlanA.legacyUpdate)
    }
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(ids: [id], update: replacePlanA.legacyUpdate)
    }
    // Even combined with trackerAdd, stale target must reject BEFORE any POST is sent.
    var mixedUpdate = removePlanA.legacyUpdate
    mixedUpdate.trackerAdd = [urlNew]
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(ids: [id], update: mixedUpdate)
    }
    // Non-nil expectedTrackerRemoveURLs missing a targetID must fail closed with zero POSTs.
    let partialExpectedMap = TorrentTrackerUpdate(
      trackerRemove: [0, 1],
      expectedTrackerRemoveURLs: [1: urlB]
    )
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(ids: [id], update: partialExpectedMap)
    }
    let removedPosts = transport.requests().dropFirst(beforeRemovedCount)
      .filter { $0.method == "POST" }
    #expect(removedPosts.isEmpty)

    // 4. Disappeared index without expectedURL must throw for both remove and replace.
    currentURLs.set(trackersJSON([]))
    let beforeEmptyCount = transport.requests().count
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(
        ids: [id],
        update: TorrentTrackerUpdate(trackerRemove: [0])
      )
    }
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(
        ids: [id],
        update: TorrentTrackerUpdate(
          trackerReplace: [TorrentTrackerReplacement(id: 0, announce: urlNew)]
        )
      )
    }
    let emptyPosts = transport.requests().dropFirst(beforeEmptyCount)
      .filter { $0.method == "POST" }
    #expect(emptyPosts.isEmpty)

    // 5. Batch replace plan carries expectedAnnounce and rejects when A disappeared.
    let torrent = Torrent(
      id: id,
      name: "Fixture",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1024,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: initialTrackers
    )
    let preview = BatchTrackerReplacePlanner.preview(
      torrents: [torrent],
      find: "alpha.example.org",
      replace: "delta.example.org"
    )
    let batchPlan = try #require(preview.torrentPlans.first)
    #expect(batchPlan.replacements.first?.expectedAnnounce == urlA)
    currentURLs.set(trackersJSON([urlB]))
    let beforeBatchCount = transport.requests().count
    await #expect(throws: staleError) {
      try await backend.setTorrentTrackers(
        ids: [id],
        update: TorrentTrackerUpdate(trackerReplace: batchPlan.replacements)
      )
    }
    let batchPosts = transport.requests().dropFirst(beforeBatchCount)
      .filter { $0.method == "POST" }
    #expect(batchPosts.isEmpty)
  }

  private func parseFormBody(_ body: String) -> [String: String] {
    var result: [String: String] = [:]
    for pair in body.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      let rawKey = String(parts[0]).replacingOccurrences(of: "+", with: " ")
      let rawValue =
        parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
      let key = rawKey.removingPercentEncoding ?? rawKey
      let value = rawValue.removingPercentEncoding ?? rawValue
      result[key] = value
    }
    return result
  }

  @Test("Strict qBittorrent 5.1 fixture validates editTracker and setShareLimits form bodies")
  func testStrictQBittorrent51EditTrackerAndShareLimits() async throws {
    let hash1 = String(repeating: "1", count: 40)
    let hash2 = String(repeating: "2", count: 40)
    let origURL = "https://old.example.org/announce"
    let newURL = "https://new.example.org/announce"

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.1.4".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash1)": {
                  "name": "Legacy1",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.5,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 60
                },
                "\(hash2)": {
                  "name": "Legacy2",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 2.0,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 60
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"\#(origURL)","status":2,"tier":0,"num_peers":0,"msg":""}]"#
        )
      }
      if url.path.hasSuffix("/torrents/editTracker") {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let fields = self.parseFormBody(body)
        guard fields["hash"] != nil, fields["origUrl"] != nil, fields["newUrl"] != nil else {
          return (
            Data("Missing required parameters".utf8),
            makeQBitHTTPResponse(url: url, statusCode: 400)
          )
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let fields = self.parseFormBody(body)
        guard fields["hashes"] != nil,
          fields["ratioLimit"] != nil,
          fields["seedingTimeLimit"] != nil,
          fields["inactiveSeedingTimeLimit"] != nil
        else {
          return (
            Data("Missing required parameters".utf8),
            makeQBitHTTPResponse(url: url, statusCode: 400)
          )
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    try await backend.setTorrentTrackers(
      ids: [TorrentID(hash1)],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: newURL, expectedAnnounce: origURL)
        ]
      )
    )
    let editReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/torrents/editTracker") }
    )
    let editFields = parseFormBody(editReq.bodyString)
    #expect(editFields["hash"] == hash1)
    #expect(editFields["origUrl"] == origURL)
    #expect(editFields["url"] == nil)
    #expect(editFields["newUrl"] == newURL)

    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash1), TorrentID(hash2)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
    )
    let limitPosts = transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }
    #expect(limitPosts.count == 1)
    let limitFields = parseFormBody(limitPosts[0].bodyString)
    #expect(limitFields["hashes"] == "\(hash1)|\(hash2)")
    #expect(limitFields["ratioLimit"] == "3.0")
    #expect(limitFields["seedingTimeLimit"] == "1440")
    #expect(limitFields["inactiveSeedingTimeLimit"] == "60")
    #expect(limitFields["shareLimitAction"] == nil)
  }

  @Test("Strict qBittorrent 5.2 fixture validates url, shareLimitAction, and mixed-action batching")
  func testStrictQBittorrent52EditTrackerAndMixedActionShareLimits() async throws {
    let hash1 = String(repeating: "a", count: 40)
    let hash2 = String(repeating: "b", count: 40)
    let hash3 = String(repeating: "c", count: 40)
    let hash4 = String(repeating: "d", count: 40)
    let origURL = "https://old52.example.org/announce"
    let newURL = "https://new52.example.org/announce"
    let syncStep = LockedIntBox(0)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        let step = syncStep.increment()
        if step == 1 {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hash1)": {
                    "name": "T1",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60,
                    "share_limit_action": "Stop"
                  },
                  "\(hash2)": {
                    "name": "T2",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60,
                    "share_limit_action": "Default"
                  },
                  "\(hash3)": {
                    "name": "T3",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60,
                    "share_limit_action": "Stop"
                  },
                  "\(hash4)": {
                    "name": "T4",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60,
                    "share_limit_action": "EnableSuperSeeding"
                  }
                }
              }
              """
          )
        }
        // Delta omits share_limit_action for hash1/hash2/hash3 and updates hash4's action.
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents": {
                "\(hash1)": { "upspeed": 512 },
                "\(hash4)": { "share_limit_action": "RemoveWithContent" }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        // A full sync can lag behind torrents/info when another client changes an action.
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {"hash":"\(hash1)","share_limit_action":"Stop"},
              {"hash":"\(hash2)","share_limit_action":"Remove"},
              {"hash":"\(hash3)","share_limit_action":"Stop"},
              {"hash":"\(hash4)","share_limit_action":"RemoveWithContent"}
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"\#(origURL)","status":2,"tier":0,"num_peers":0,"msg":""}]"#
        )
      }
      if url.path.hasSuffix("/torrents/editTracker") {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let fields = self.parseFormBody(body)
        guard fields["hash"] != nil, fields["url"] != nil, fields["newUrl"] != nil else {
          return (
            Data("Missing required parameters: url".utf8),
            makeQBitHTTPResponse(url: url, statusCode: 400)
          )
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let fields = self.parseFormBody(body)
        guard fields["hashes"] != nil,
          fields["ratioLimit"] != nil,
          fields["seedingTimeLimit"] != nil,
          fields["inactiveSeedingTimeLimit"] != nil,
          let action = fields["shareLimitAction"], !action.isEmpty
        else {
          return (
            Data("Missing required parameters: shareLimitAction".utf8),
            makeQBitHTTPResponse(url: url, statusCode: 400)
          )
        }
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    _ = try await backend.getTorrentDelta(target: .recentlyActive)

    try await backend.setTorrentTrackers(
      ids: [TorrentID(hash1)],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: newURL, expectedAnnounce: origURL)
        ]
      )
    )
    let editReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/torrents/editTracker") }
    )
    let editFields = parseFormBody(editReq.bodyString)
    #expect(editFields["hash"] == hash1)
    #expect(editFields["url"] == origURL)
    #expect(editFields["origUrl"] == nil)
    #expect(editFields["newUrl"] == newURL)

    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash1), TorrentID(hash2), TorrentID(hash3), TorrentID(hash4)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.5)
    )
    let limitPosts = transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }
    #expect(limitPosts.count == 3)

    let group1 = parseFormBody(limitPosts[0].bodyString)
    #expect(group1["hashes"] == "\(hash1)|\(hash3)")
    #expect(group1["ratioLimit"] == "2.5")
    #expect(group1["seedingTimeLimit"] == "1440")
    #expect(group1["inactiveSeedingTimeLimit"] == "60")
    #expect(group1["shareLimitAction"] == "Stop")

    let group2 = parseFormBody(limitPosts[1].bodyString)
    #expect(group2["hashes"] == hash2)
    #expect(group2["shareLimitAction"] == "Remove")

    let group3 = parseFormBody(limitPosts[2].bodyString)
    #expect(group3["hashes"] == hash4)
    #expect(group3["shareLimitAction"] == "RemoveWithContent")
  }

  @Test("editTracker sends both url and origUrl when webapiVersion discovery fails")
  func testEditTrackerSendsBothFieldsWhenVersionUnknown() async throws {
    let hash = String(repeating: "e", count: 40)
    let origURL = "https://old-unknown.example.org/announce"
    let newURL = "https://new-unknown.example.org/announce"

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") || url.path.hasSuffix("/app/version") {
        return (Data(), makeQBitHTTPResponse(url: url, statusCode: 500))
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"\#(origURL)","status":2,"tier":0,"num_peers":0,"msg":""}]"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    try await backend.setTorrentTrackers(
      ids: [TorrentID(hash)],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: newURL, expectedAnnounce: origURL)
        ]
      )
    )
    let editReq = try #require(
      transport.requests().last { $0.path.hasSuffix("/torrents/editTracker") }
    )
    let fields = parseFormBody(editReq.bodyString)
    #expect(fields["hash"] == hash)
    #expect(fields["url"] == origURL)
    #expect(fields["origUrl"] == origURL)
    #expect(fields["newUrl"] == newURL)
  }

  @Test("qBittorrent 5.2 setShareLimits fails closed when share_limit_action is unknown")
  func testQBittorrent52SetShareLimitsFailsClosedOnUnknownAction() async throws {
    let hash1 = String(repeating: "5", count: 40)
    let hash2 = String(repeating: "6", count: 40)
    let infoAction = LockedString("")

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash1)": {
                  "name": "KnownAction",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.5,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 60,
                  "share_limit_action": "Stop"
                },
                "\(hash2)": {
                  "name": "MissingAction",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.5,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 60
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        let currentAction = infoAction.value
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash1)",
                "share_limit_action": "Stop"
              },
              {
                "hash": "\(hash2)",
                "name": "MissingAction",
                "state": "uploading",
                "size": 100,
                "ratio_limit": 1.5,
                "seeding_time_limit": 1440,
                "inactive_seeding_time_limit": 60,
                "share_limit_action": "\(currentAction)"
              }
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    // Missing/empty share_limit_action on hash2 must fail closed before sending any POST.
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(hash1), TorrentID(hash2)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.0)
      )
    }
    let failedPosts = transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }
    #expect(failedPosts.isEmpty)

    // Once torrents/info reports the action, the mixed batch succeeds and preserves both actions.
    infoAction.set("RemoveWithContent")
    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash1), TorrentID(hash2)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.0)
    )
    let recoveredPosts = transport.requests().filter {
      $0.path.hasSuffix("/torrents/setShareLimits")
    }
    #expect(recoveredPosts.count == 2)
    #expect(parseFormBody(recoveredPosts[0].bodyString)["shareLimitAction"] == "Stop")
    #expect(parseFormBody(recoveredPosts[1].bodyString)["shareLimitAction"] == "RemoveWithContent")
  }

  @Test("WebAPI 2.12.1 and 2.13.0 split shareLimitAction and editTracker url thresholds")
  func testWebAPI2121And2130ThresholdSplit() async throws {
    let hash = String(repeating: "7", count: 40)
    let origURL = "https://old-split.example.org/announce"
    let newURL = "https://new-split.example.org/announce"

    // 1. WebAPI 2.12.1: requires shareLimitAction on setShareLimits, still uses origUrl on edit.
    let transport2121 = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.12.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.0-alpha".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"\#(origURL)","status":2,"tier":0,"num_peers":0,"msg":""}]"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash)",
                "name": "Split2121",
                "state": "uploading",
                "size": 100,
                "ratio_limit": 1.0,
                "seeding_time_limit": 1440,
                "inactive_seeding_time_limit": 60,
                "share_limit_action": "Stop"
              }
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend2121 = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport2121
    )
    try await backend2121.setTorrentTrackers(
      ids: [TorrentID(hash)],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: newURL, expectedAnnounce: origURL)
        ]
      )
    )
    let edit2121 = try #require(
      transport2121.requests().last { $0.path.hasSuffix("/torrents/editTracker") }
    )
    let editFields2121 = parseFormBody(edit2121.bodyString)
    #expect(editFields2121["origUrl"] == origURL)
    #expect(editFields2121["url"] == nil)
    #expect(editFields2121["newUrl"] == newURL)

    try await backend2121.setTorrentSeedingLimits(
      ids: [TorrentID(hash)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.0)
    )
    let limit2121 = try #require(
      transport2121.requests().last { $0.path.hasSuffix("/torrents/setShareLimits") }
    )
    #expect(parseFormBody(limit2121.bodyString)["shareLimitAction"] == "Stop")

    // 2. WebAPI 2.13.0: uses url (without origUrl) on editTracker.
    let transport2130 = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.13.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"url":"\#(origURL)","status":2,"tier":0,"num_peers":0,"msg":""}]"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend2130 = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport2130
    )
    try await backend2130.setTorrentTrackers(
      ids: [TorrentID(hash)],
      update: TorrentTrackerUpdate(
        trackerReplace: [
          TorrentTrackerReplacement(id: 0, announce: newURL, expectedAnnounce: origURL)
        ]
      )
    )
    let edit2130 = try #require(
      transport2130.requests().last { $0.path.hasSuffix("/torrents/editTracker") }
    )
    let editFields2130 = parseFormBody(edit2130.bodyString)
    #expect(editFields2130["url"] == origURL)
    #expect(editFields2130["origUrl"] == nil)
    #expect(editFields2130["newUrl"] == newURL)
  }

  @Test("Unknown version setShareLimits runs second-pass fetch and fails closed on missing action")
  func testUnknownVersionSecondPassFetchAndFailClosed() async throws {
    let cachedHash = String(repeating: "8", count: 40)
    let uncachedHash = String(repeating: "9", count: 40)
    let cachedInfoAction = LockedString("")

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") || url.path.hasSuffix("/app/version") {
        return (Data(), makeQBitHTTPResponse(url: url, statusCode: 500))
      }
      if url.path.hasSuffix("/sync/maindata") {
        // Cached torrent omits share_limit_action; uncached torrent is not in cache.
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(cachedHash)": {
                  "name": "CachedNoAction",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.2,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 45
                }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        let queryHashes =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "hashes" })?.value ?? ""
        if queryHashes == uncachedHash {
          return makeQBitJSONResponse(
            url: url,
            json: """
              [
                {
                  "hash": "\(uncachedHash)",
                  "name": "UncachedWithAction",
                  "state": "uploading",
                  "size": 100,
                  "ratio_limit": 1.5,
                  "seeding_time_limit": 1440,
                  "inactive_seeding_time_limit": 45,
                  "share_limit_action": "Remove"
                }
              ]
              """
          )
        }
        // Second-pass fetch for cachedHash omits limits to also verify merge preserves existing.
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(cachedHash)",
                "share_limit_action": "\(cachedInfoAction.value)"
              }
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    // 1. When second-pass fetch still returns empty action, fail closed with zero POSTs.
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(cachedHash), TorrentID(uncachedHash)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
      )
    }
    #expect(transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }.isEmpty)

    // 2. When second-pass fetch returns "Stop", both actions and cached limits are preserved.
    cachedInfoAction.set("Stop")
    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(cachedHash), TorrentID(uncachedHash)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
    )
    let posts = transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }
    #expect(posts.count == 2)
    let first = parseFormBody(posts[0].bodyString)
    let second = parseFormBody(posts[1].bodyString)
    #expect(first["hashes"] == cachedHash)
    #expect(first["shareLimitAction"] == "Stop")
    #expect(first["seedingTimeLimit"] == "1440")
    #expect(first["inactiveSeedingTimeLimit"] == "45")
    #expect(second["hashes"] == uncachedHash)
    #expect(second["shareLimitAction"] == "Remove")
  }

  @Test("Empty action triggers a refetch even without a WebAPI version", arguments: [true, false])
  func testEmptyShareLimitActionDeltaClearsCacheAndRefetches(knownAPI: Bool) async throws {
    let hash = String(repeating: "4", count: 40)
    let syncStep = LockedIntBox(0)

    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        if !knownAPI { return (Data(), makeQBitHTTPResponse(url: url, statusCode: 500)) }
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        if syncStep.increment() == 1 {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hash)": {
                    "name": "ClearedAction",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60,
                    "share_limit_action": "Stop"
                  }
                }
              }
              """
          )
        }
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents": {
                "\(hash)": { "share_limit_action": "" }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash)",
                "share_limit_action": "EnableSuperSeeding"
              }
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    _ = try await backend.getTorrentDelta(target: .recentlyActive)

    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2.2)
    )
    let infoCalls = transport.requests().filter { $0.path.hasSuffix("/torrents/info") }
    #expect(infoCalls.count == 1)
    let limitPost = try #require(
      transport.requests().last { $0.path.hasSuffix("/torrents/setShareLimits") }
    )
    let fields = parseFormBody(limitPost.bodyString)
    #expect(fields["shareLimitAction"] == "EnableSuperSeeding")
    #expect(fields["seedingTimeLimit"] == "1440")
    #expect(fields["inactiveSeedingTimeLimit"] == "60")
  }

  @Test(
    "A sync invalidates stale share actions during lookup or a grouped POST",
    arguments: ["lookup", "changed", "repeated", "read"]
  )
  func testShareActionChangesDuringBatch(scenario: String) async throws {
    let duringLookup = scenario == "lookup"
    let a = String(repeating: "a", count: 40)
    let b = String(repeating: "b", count: 40)
    let gate = QBitAsyncGate()
    let syncStep = LockedIntBox(0)
    let posts = LockedIntBox(0)
    let lastAction = LockedString("")
    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        let initial = syncStep.increment() == 1
        let first = initial ? "Remove" : (duringLookup ? "" : "Stop")
        // A later sync can confirm the original Stop after info reported a different action.
        let original = scenario == "repeated" ? "Stop" : "RemoveWithContent"
        let second = duringLookup ? "" : (initial ? original : "Stop")
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid": \(initial ? 1 : 2), "full_update": \(initial), "torrents": {
              "\(a)": {"share_limit_action": "\(first)"},
              "\(b)": {"share_limit_action": "\(second)"}
            }}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        if duringLookup { await gate.signalEnteredAndWait() }
        let first = posts.value == 0 ? "Remove" : "Stop"
        let second = posts.value == 0 ? "RemoveWithContent" : "Stop"
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(a)","share_limit_action":"\(first)"},
             {"hash":"\(b)","share_limit_action":"\(second)"}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        lastAction.set(parseFormBody(body)["shareLimitAction"] ?? "")
        if posts.increment() == 1 && !duringLookup { await gate.signalEnteredAndWait() }
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    let update = TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
    let task = Task {
      try await backend.setTorrentSeedingLimits(ids: [TorrentID(a), TorrentID(b)], update: update)
    }
    await gate.waitUntilEntered()
    if scenario == "read" {
      _ = try await backend.getTorrents(
        ids: nil, includeFiles: false, includeFileStats: nil, includePeers: false,
        includePieces: false
      )
    } else {
      _ = try await backend.getTorrentDelta(target: .recentlyActive)
    }
    await gate.open()
    await #expect(throws: TransmissionRPCError.self) { try await task.value }
    #expect(posts.value == (duringLookup ? 0 : 1))
    if !duringLookup {
      // The first POST's response must not roll back the newer cached action either.
      try await backend.setTorrentSeedingLimits(ids: [TorrentID(a)], update: update)
      #expect(lastAction.value == "Stop")
    }
  }

  @Test("An edit stalled in version discovery cannot overwrite a newer share limit")
  func testShareLimitVersionDiscoveryRace() async throws {
    let hash = String(repeating: "d", count: 40)
    let gate = QBitAsyncGate()
    let versions = LockedIntBox()
    let posts = LockedIntBox()
    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        if versions.increment() == 1 { await gate.signalEnteredAndWait() }
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(
          url: url, json: #"[{"hash":"\#(hash)","share_limit_action":"Stop"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        posts.increment()
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(parseFormBody(body)["ratioLimit"] == "2.0")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    let older = Task {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(hash)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 1)
      )
    }
    await gate.waitUntilEntered()
    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(hash)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2)
    )
    await gate.open()
    await #expect(throws: TransmissionRPCError.self) { try await older.value }
    #expect(posts.value == 1)
  }

  @Test("Action support applies to unselected torrents until a session reset")
  func testShareLimitActionEvidenceAcrossSelections() async throws {
    let a = String(repeating: "a", count: 40)
    let b = String(repeating: "b", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid":1,"full_update":true,"torrents":{
              "\(a)":{"share_limit_action":"Stop"},"\(b)":{"ratio_limit":1.0}
            }}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: #"[{"hash":"\#(b)","ratio_limit":1.0}]"#)
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data(), makeQBitHTTPResponse(url: url, statusCode: 500))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)
    let update = TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 2)
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setTorrentSeedingLimits(ids: [TorrentID(b)], update: update)
    }
    #expect(!transport.requests().contains { $0.path.hasSuffix("/torrents/setShareLimits") })
    await backend.clearSession()
    try await backend.setTorrentSeedingLimits(ids: [TorrentID(b)], update: update)
    #expect(
      transport.requests().filter { $0.path.hasSuffix("/torrents/setShareLimits") }.count == 1)
  }

  @Test("A newer edit supersedes a pending share-limit group", arguments: [true, false])
  func testOverlappingShareLimitWrites(cached: Bool) async throws {
    let a = String(repeating: "1", count: 40)
    let b = String(repeating: "2", count: 40)
    let gate = QBitAsyncGate()
    let posts = LockedIntBox(0)
    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid":1,"full_update":true,"torrents":{
              "\(b)":{"share_limit_action":"RemoveWithContent","ratio_limit":1.0}
            }}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        let action = posts.value == 0 ? "RemoveWithContent" : "Stop"
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(a)","share_limit_action":"Stop"},
             {"hash":"\(b)","share_limit_action":"\(action)","ratio_limit":1.0}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        if posts.increment() == 1 {
          await gate.signalEnteredAndWait()
        } else {
          let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
          #expect(parseFormBody(body)["shareLimitAction"] == "Stop")
        }
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    if cached { _ = try await backend.getTorrentDelta(target: .all) }
    let older = Task {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(a), TorrentID(b)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
      )
    }
    await gate.waitUntilEntered()
    try await backend.setTorrentSeedingLimits(
      ids: [TorrentID(b)],
      update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 1.0)
    )
    await gate.open()
    await #expect(throws: TransmissionRPCError.self) { try await older.value }
    #expect(posts.value == 2)
  }

  @Test("Matching or unrelated sync data allows a pending edit", arguments: [true, false])
  func testNonconflictingShareLimitSync(matching: Bool) async throws {
    let hash = String(repeating: "b", count: 40)
    let gate = QBitAsyncGate()
    let posts = LockedIntBox(0)
    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        let observed = matching ? hash : String(repeating: "c", count: 40)
        return makeQBitJSONResponse(
          url: url,
          json: """
            {"rid":1,"full_update":true,"torrents":{"\(observed)":{"share_limit_action":"Stop"}}}
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        await gate.signalEnteredAndWait()
        return makeQBitJSONResponse(
          url: url, json: #"[{"hash":"\#(hash)","share_limit_action":"Stop"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/setShareLimits") { posts.increment() }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""), transport: transport
    )
    let task = Task {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(hash)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 3.0)
      )
    }
    await gate.waitUntilEntered()
    _ = try await backend.getTorrentDelta(target: .all)
    await gate.open()
    try await task.value
    #expect(posts.value == 1)
  }

  @Test("A concurrent cache fill conflicting with torrents/info blocks the write")
  func testConcurrentSyncUpdateNotOverwrittenByStaleShareLimitFetch() async throws {
    let hash = String(repeating: "3", count: 40)
    let infoGate = QBitAsyncGate()
    let syncStep = LockedIntBox(0)
    let capturedBody = LockedString("")

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.15.1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/sync/maindata") {
        if syncStep.increment() == 1 {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hash)": {
                    "name": "RacingTorrent",
                    "state": "uploading",
                    "size": 100,
                    "ratio_limit": 1.0,
                    "seeding_time_limit": 1440,
                    "inactive_seeding_time_limit": 60
                  }
                }
              }
              """
          )
        }
        return makeQBitJSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents": {
                "\(hash)": { "share_limit_action": "RemoveWithContent" }
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        await infoGate.signalEnteredAndWait()
        return makeQBitJSONResponse(
          url: url,
          json: """
            [
              {
                "hash": "\(hash)",
                "name": "RacingTorrent",
                "state": "uploading",
                "size": 100,
                "ratio_limit": 1.0,
                "seeding_time_limit": 1440,
                "inactive_seeding_time_limit": 60,
                "share_limit_action": "Stop"
              }
            ]
            """
        )
      }
      if url.path.hasSuffix("/torrents/setShareLimits") {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        capturedBody.set(body)
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    _ = try await backend.getTorrentDelta(target: .all)

    let limitTask = Task {
      try await backend.setTorrentSeedingLimits(
        ids: [TorrentID(hash)],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .single, seedRatioLimit: 4.0)
      )
    }

    await infoGate.waitUntilEntered()
    // Completion order cannot establish whether the sync or the info result is fresher.
    _ = try await backend.getTorrentDelta(target: .recentlyActive)
    await infoGate.open()

    await #expect(throws: TransmissionRPCError.self) { try await limitTask.value }
    #expect(capturedBody.value.isEmpty)
  }

  @Test("Cancelled sync/maindata during tracker hydration resets rid to restore rate")
  func testCancelledSyncDuringTrackerHydrationResetsRid() async throws {
    actor SyncState {
      var servedRate = 1024
      var syncCount = 0
      var maindataQueries: [String] = []

      func next(query: String) -> (rid: Int, rate: Int, isFirstSync: Bool) {
        maindataQueries.append(query)
        syncCount += 1
        let isFirstSync = syncCount == 1
        if syncCount == 2 {
          servedRate = 2048
        }
        return (syncCount, servedRate, isFirstSync)
      }

      func queries() -> [String] {
        maindataQueries
      }
    }

    let hash = String(repeating: "f", count: 40)
    let trackerStarted = AsyncSignal()
    let trackerGate = AsyncGate()
    let syncState = SyncState()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let query = url.query ?? ""
        let queryRid =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "rid" })?.value
          .flatMap(Int.init) ?? 0
        let (responseRid, currentRate, isFirstSync) = await syncState.next(query: query)
        if queryRid == 0 {
          let trackerField = isFirstSync ? "https://pt.example.org/announce" : ""
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": \(responseRid),
                "full_update": true,
                "torrents": {
                  "\(hash)": {
                    "name": "Fixture",
                    "state": "uploading",
                    "progress": 1.0,
                    "size": 4096,
                    "total_size": 4096,
                    "amount_left": 0,
                    "dlspeed": 0,
                    "upspeed": \(currentRate),
                    "tracker": "\(trackerField)",
                    "trackers_count": 1
                  }
                },
                "server_state": {
                  "dl_info_speed": 0,
                  "up_info_speed": \(currentRate)
                }
              }
              """
          )
        }
        if responseRid == 2 {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 2,
                "torrents": {
                  "\(hash)": {
                    "upspeed": 2048,
                    "tracker": "",
                    "trackers_count": 1
                  }
                },
                "server_state": {
                  "up_info_speed": 2048
                }
              }
              """
          )
        }
        // Empty subsequent incremental delta simulating an already-consumed RID.
        return makeQBitJSONResponse(url: url, json: #"{"rid":\#(responseRid)}"#)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        await trackerStarted.signal()
        await trackerGate.wait()
        try Task.checkCancellation()
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let initial = try await backend.getTorrentDelta(target: .all)
    #expect(initial.sessionStats?.uploadSpeed == 1024)

    let cancelledTask = Task {
      try await backend.getRecentlyActiveTorrents()
    }
    await trackerStarted.wait()
    cancelledTask.cancel()
    await trackerGate.open()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }

    let recovered = try await backend.getRecentlyActiveTorrents()
    #expect(recovered.sessionStats?.uploadSpeed == 2048)
    #expect(recovered.torrents.first?.rateUpload == 2048)
    let queries = await syncState.queries()
    #expect(queries == ["rid=0", "rid=1", "rid=0"])
  }

  enum Overlap: CaseIterable, Sendable {
    case incremental, full, probingIncremental, resetDuringProbe
  }

  @Test("Only independent syncs survive a cancelled RID", arguments: Overlap.allCases)
  func testOverlappingSyncCannotOverwriteCancelledRidReset(overlap: Overlap) async throws {
    actor RaceState {
      var servedRate = 1024
      var syncCount = 0
      var maindataQueries: [String] = []

      func next(query: String) -> (rid: Int, rate: Int, isFirstSync: Bool) {
        maindataQueries.append(query)
        syncCount += 1
        let isFirstSync = syncCount == 1
        if syncCount == 2 {
          servedRate = 2048
        }
        return (syncCount, servedRate, isFirstSync)
      }

      func queries() -> [String] {
        maindataQueries
      }
    }

    let hash = String(repeating: "a", count: 40)
    let otherHash = String(repeating: "b", count: 40)
    let removedHash = String(repeating: "c", count: 40)
    let readdedHash = String(repeating: "d", count: 40)
    let probeSecond = overlap == .probingIncremental || overlap == .resetDuringProbe
    let trackerStarted = AsyncSignal()
    let trackerGate = AsyncGate()
    let secondSyncStarted = AsyncSignal()
    let secondSyncGate = AsyncGate()
    let raceState = RaceState()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let query = url.query ?? ""
        let queryRid =
          URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first(where: { $0.name == "rid" })?.value
          .flatMap(Int.init) ?? 0
        let (responseRid, currentRate, isFirstSync) = await raceState.next(query: query)
        if responseRid == 3 {
          if probeSecond {
            return makeQBitJSONResponse(
              url: url,
              json: """
                {
                  "rid":3,
                  "torrents_removed":["\(removedHash)","\(readdedHash)"],
                  "torrents":{
                    "\(otherHash)":{"state":"uploading","tracker":"","trackers_count":1}
                  }
                }
                """
            )
          }
          await secondSyncStarted.signal()
          await secondSyncGate.wait()
        }
        if queryRid == 0 {
          var extraTorrents = ""
          if probeSecond {
            let removed = isFirstSync ? "\"\(removedHash)\":{}," : ""
            extraTorrents = """
              \(removed)
              "\(readdedHash)":{"name":"Readded"},
              "\(otherHash)":{"name":"Other","state":"uploading"},
              """
          }
          let trackerField = isFirstSync ? "https://pt.example.org/announce" : ""
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": \(responseRid),
                "full_update": true,
                "torrents": {
                  \(extraTorrents)
                  "\(hash)": {
                    "name": "Fixture",
                    "state": "uploading",
                    "progress": 1.0,
                    "size": 4096,
                    "total_size": 4096,
                    "amount_left": 0,
                    "dlspeed": 0,
                    "upspeed": \(currentRate),
                    "tracker": "\(trackerField)",
                    "trackers_count": 1
                  }
                },
                "server_state": {
                  "dl_info_speed": 0,
                  "up_info_speed": \(currentRate)
                }
              }
              """
          )
        }
        if responseRid == 2 {
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 2,
                "torrents": {
                  "\(hash)": {
                    "upspeed": 2048,
                    "tracker": "",
                    "trackers_count": 1
                  }
                },
                "server_state": {
                  "up_info_speed": 2048
                }
              }
              """
          )
        }
        return makeQBitJSONResponse(url: url, json: #"{"rid":\#(responseRid)}"#)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        if url.query?.contains(otherHash) == true {
          await secondSyncStarted.signal()
          await secondSyncGate.wait()
          return makeQBitJSONResponse(url: url, json: "[]")
        }
        await trackerStarted.signal()
        await trackerGate.wait()
        try Task.checkCancellation()
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let initial = try await backend.getTorrentDelta(target: .all)
    #expect(initial.sessionStats?.uploadSpeed == 1024)

    let firstTask = Task {
      try await backend.getRecentlyActiveTorrents()
    }
    await trackerStarted.wait()

    let secondTask = Task {
      try await backend.getTorrentDelta(target: overlap == .full ? .all : .recentlyActive)
    }
    await secondSyncStarted.wait()

    firstTask.cancel()
    await trackerGate.open()
    await #expect(throws: CancellationError.self) {
      _ = try await firstTask.value
    }

    if overlap == .resetDuringProbe {
      await backend.clearSession()
    }
    await secondSyncGate.open()
    if overlap == .full {
      let full = try await secondTask.value
      #expect(full.torrents.first?.rateUpload == 2048)
      _ = try await backend.getRecentlyActiveTorrents()
      #expect(await raceState.queries() == ["rid=0", "rid=1", "rid=0", "rid=3"])
      return
    }
    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await secondTask.value
    }

    let recovered = try await backend.getRecentlyActiveTorrents()
    #expect(recovered.sessionStats?.uploadSpeed == 2048)
    #expect(recovered.torrents.first { $0.id == TorrentID(hash) }?.rateUpload == 2048)
    if probeSecond {
      #expect(initial.torrents.contains { $0.id == TorrentID(removedHash) })
      #expect(recovered.torrents.contains { $0.id == TorrentID(readdedHash) })
      let expectedRemovals = overlap == .resetDuringProbe ? [] : [TorrentID(removedHash)]
      #expect(recovered.removedIDs == expectedRemovals)
      if overlap == .probingIncremental {
        let merged = TorrentDeltaMerger.merge(
          current: initial.torrents, updated: recovered.torrents, removedIDs: recovered.removedIDs
        )
        #expect(Set(merged.map(\.id)) == Set(recovered.torrents.map(\.id)))
      }
    }
    let queries = await raceState.queries()
    #expect(queries == ["rid=0", "rid=1", "rid=2", "rid=0"])
    if probeSecond {
      let nextFull = try await backend.getTorrentDelta(target: .all)
      #expect(nextFull.removedIDs.isEmpty)
    }
  }

  @Test("Incremental session counts match full recomputation across all mutations")
  func testIncrementalSessionCountsMatchFullRecomputation() async throws {
    func hexHash(_ index: Int) -> String {
      String(format: "%040x", index)
    }

    actor ScriptedState {
      var step = 0

      func nextStep() -> Int {
        step += 1
        return step
      }
    }

    let script = ScriptedState()
    let hashes = (1...14).map(hexHash)
    let inspectorHash = hexHash(99)
    let otherHost = "other.example.org"

    let fullPayload: String = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(hashes[0])": {"name": "t0", "state": "stoppedUP"},
          "\(hashes[1])": {"name": "t1", "state": "pausedDL"},
          "\(hashes[2])": {"name": "t2", "state": "error"},
          "\(hashes[3])": {"name": "t3", "state": "missingFiles"},
          "\(hashes[4])": {"name": "t4", "state": "unknownState"},
          "\(hashes[5])": {"name": "t5", "state": "uploading"},
          "\(hashes[6])": {"name": "t6", "state": "downloading"},
          "\(hashes[7])": {"name": "t7", "state": "stalledUP"},
          "\(hashes[8])": {"name": "t8", "state": "checkingDL"},
          "\(hashes[9])": {"name": "t9", "state": "queuedDL"}
        },
        "server_state": {
          "dl_info_speed": 100,
          "up_info_speed": 200
        }
      }
      """

    let deltaPayload: String = """
      {
        "rid": 2,
        "torrents": {
          "\(hashes[5])": {"state": "stoppedUP"},
          "\(hashes[0])": {"state": "uploading"},
          "\(hashes[6])": {"state": "stalledUP"},
          "\(hashes[1])": {"state": "error"},
          "\(hashes[7])": {"upspeed": 50},
          "\(hashes[10])": {"name": "t10", "state": "uploading"},
          "\(hashes[11])": {"name": "t11"},
          "\(hashes[12])": {"name": "t12", "state": "stoppedDL"}
        },
        "torrents_removed": [
          "\(hashes[8])",
          "\(hashes[2])",
          "\(hashes[13])",
          "\(hashes[12])"
        ],
        "server_state": {
          "dl_info_speed": 300,
          "up_info_speed": 400
        }
      }
      """

    let idlePayload: String = """
      {
        "rid": 3,
        "server_state": {
          "up_info_speed": 500
        }
      }
      """

    let smallerFullPayload: String = """
      {
        "rid": 4,
        "full_update": true,
        "torrents": {
          "\(hashes[0])": {"name": "r0", "state": "stoppedUP"},
          "\(hashes[1])": {"name": "r1", "state": "uploading"}
        },
        "server_state": {
          "dl_info_speed": 10,
          "up_info_speed": 20
        }
      }
      """

    let emptyFullPayload: String = """
      {
        "rid": 5,
        "full_update": true,
        "torrents": {},
        "server_state": {
          "dl_info_speed": 0,
          "up_info_speed": 0
        }
      }
      """

    let afterResetPayload: String = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(hashes[3])": {"name": "a0", "state": "downloading"}
        },
        "server_state": {
          "dl_info_speed": 70,
          "up_info_speed": 80
        }
      }
      """

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let step = await script.nextStep()
        switch step {
        case 1: return makeQBitJSONResponse(url: url, json: fullPayload)
        case 2: return makeQBitJSONResponse(url: url, json: deltaPayload)
        case 3: return makeQBitJSONResponse(url: url, json: idlePayload)
        case 4: return makeQBitJSONResponse(url: url, json: smallerFullPayload)
        case 5: return makeQBitJSONResponse(url: url, json: emptyFullPayload)
        default: return makeQBitJSONResponse(url: url, json: afterResetPayload)
        }
      }
      if url.path.hasSuffix("/transfer/info") {
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed":300,"up_info_speed":500,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/delete") {
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/info") {
        let state = url.host == otherHost ? "uploading" : "stoppedDL"
        return makeQBitJSONResponse(
          url: url,
          json: """
            [{"hash":"\(inspectorHash)","name":"insp","state":"\(state)"}]
            """
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return makeQBitJSONResponse(url: url, json: "{}")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let decoder = JSONDecoder()

    struct RefPatch: Decodable {
      let hash: String?
      let state: String?
    }
    struct RefServerState: Decodable {
      let dlInfoSpeed: Int64?
      let upInfoSpeed: Int64?

      enum CodingKeys: String, CodingKey {
        case dlInfoSpeed = "dl_info_speed"
        case upInfoSpeed = "up_info_speed"
      }
    }
    struct RefMainData: Decodable {
      let fullUpdate: Bool?
      let torrents: [String: RefPatch]?
      let torrentsRemoved: [String]?
      let serverState: RefServerState?

      enum CodingKeys: String, CodingKey {
        case fullUpdate = "full_update"
        case torrents
        case torrentsRemoved = "torrents_removed"
        case serverState = "server_state"
      }
    }

    func isStoppedState(_ state: String) -> Bool {
      switch state {
      case "pausedDL", "pausedUP", "stoppedDL", "stoppedUP", "error", "missingFiles":
        return true
      case "checkingDL", "checkingUP", "checkingResumeData", "moving",
        "queuedDL", "queuedUP",
        "downloading", "forcedDL", "stalledDL", "metaDL", "forcedMetaDL", "allocating",
        "uploading", "forcedUP", "stalledUP":
        return false
      default:
        return true
      }
    }

    var referenceStates: [String: String] = [:]
    var refDlSpeed: Int64 = 0
    var refUpSpeed: Int64 = 0

    func expectedStats() -> (total: Int, paused: Int, active: Int, dl: Int64, up: Int64) {
      let total = referenceStates.count
      let paused = referenceStates.values.filter(isStoppedState).count
      return (total, paused, max(0, total - paused), refDlSpeed, refUpSpeed)
    }

    func applyReference(
      _ json: String
    ) throws -> (total: Int, paused: Int, active: Int, dl: Int64, up: Int64) {
      let response = try decoder.decode(RefMainData.self, from: Data(json.utf8))
      if response.fullUpdate == true {
        referenceStates.removeAll()
        for (key, patch) in response.torrents ?? [:] {
          let normalized = TorrentID.normalize(patch.hash ?? key)
          referenceStates[normalized] = patch.state ?? "stoppedDL"
        }
      } else {
        for (key, patch) in response.torrents ?? [:] {
          let normalized = TorrentID.normalize(patch.hash ?? key)
          if let existing = referenceStates[normalized] {
            referenceStates[normalized] = patch.state ?? existing
          } else {
            referenceStates[normalized] = patch.state ?? "stoppedDL"
          }
        }
        for rawHash in response.torrentsRemoved ?? [] {
          referenceStates.removeValue(forKey: TorrentID.normalize(rawHash))
        }
      }
      if let patch = response.serverState {
        if let dl = patch.dlInfoSpeed { refDlSpeed = max(0, dl) }
        if let up = patch.upInfoSpeed { refUpSpeed = max(0, up) }
      }
      return expectedStats()
    }

    func assertMatches(
      _ stats: SessionStats?,
      _ expected: (total: Int, paused: Int, active: Int, dl: Int64, up: Int64)
    ) {
      #expect(stats?.torrentCount == expected.total)
      #expect(stats?.pausedTorrentCount == expected.paused)
      #expect(stats?.activeTorrentCount == expected.active)
      #expect(stats?.downloadSpeed == expected.dl)
      #expect(stats?.uploadSpeed == expected.up)
    }

    // 1. Full sync
    let full = try await backend.getTorrentDelta(target: .all)
    let expectedFull = try applyReference(fullPayload)
    assertMatches(full.sessionStats, expectedFull)
    #expect(full.sessionStats?.torrentCount == 10)
    #expect(full.sessionStats?.pausedTorrentCount == 5)
    #expect(full.sessionStats?.activeTorrentCount == 5)

    // 2. Mixed incremental delta
    let delta = try await backend.getRecentlyActiveTorrents()
    let expectedDelta = try applyReference(deltaPayload)
    assertMatches(delta.sessionStats, expectedDelta)

    // 3. Server-state-only idle poll
    let idle = try await backend.getRecentlyActiveTorrents()
    let expectedIdle = try applyReference(idlePayload)
    assertMatches(idle.sessionStats, expectedIdle)
    #expect(idle.torrents.isEmpty)

    // 4. Cached getSessionStats matches reference
    let cachedStats = try await backend.getSessionStats()
    #expect(cachedStats.torrentCount == expectedIdle.total)
    #expect(cachedStats.pausedTorrentCount == expectedIdle.paused)
    #expect(cachedStats.activeTorrentCount == expectedIdle.active)

    // 5. Explicit removeTorrents
    let removeID = try #require(TorrentID(validating: hashes[1]))
    try await backend.removeTorrents(ids: [removeID], deleteLocalData: false)
    referenceStates.removeValue(forKey: hashes[1])
    let afterRemove = try await backend.getSessionStats()
    let expectedAfterRemove = expectedStats()
    #expect(afterRemove.torrentCount == expectedAfterRemove.total)
    #expect(afterRemove.pausedTorrentCount == expectedAfterRemove.paused)
    #expect(afterRemove.activeTorrentCount == expectedAfterRemove.active)

    // 6. Inspector fetch inserts an uncached stopped torrent
    let inspID = try #require(TorrentID(validating: inspectorHash))
    _ = try await backend.getTorrentDelta(target: .ids([inspID]))
    referenceStates[inspectorHash] = "stoppedDL"
    let afterInspector = try await backend.getSessionStats()
    let expectedAfterInspector = expectedStats()
    #expect(afterInspector.torrentCount == expectedAfterInspector.total)
    #expect(afterInspector.pausedTorrentCount == expectedAfterInspector.paused)
    #expect(afterInspector.activeTorrentCount == expectedAfterInspector.active)

    // 7. Full reset to smaller set
    let smaller = try await backend.getTorrentDelta(target: .all)
    let expectedSmaller = try applyReference(smallerFullPayload)
    assertMatches(smaller.sessionStats, expectedSmaller)

    // 8. Full reset to empty set
    let empty = try await backend.getTorrentDelta(target: .all)
    let expectedEmpty = try applyReference(emptyFullPayload)
    assertMatches(empty.sessionStats, expectedEmpty)
    #expect(empty.sessionStats?.torrentCount == 0)
    #expect(empty.sessionStats?.pausedTorrentCount == 0)
    #expect(empty.sessionStats?.activeTorrentCount == 0)

    // 9. Session clear followed by fresh sync
    await backend.clearSession()
    let afterReset = try await backend.getTorrentDelta(target: .all)
    let expectedAfterReset = try applyReference(afterResetPayload)
    assertMatches(afterReset.sessionStats, expectedAfterReset)
    #expect(afterReset.sessionStats?.torrentCount == 1)
    #expect(afterReset.sessionStats?.pausedTorrentCount == 0)
    #expect(afterReset.sessionStats?.activeTorrentCount == 1)

    // 10. Switch profiles with a nonzero paused count. Read through the inspector
    // before a full sync can replace a stale counter. The same hash is active on B.
    _ = try await backend.getTorrentDelta(target: .ids([inspID]))
    referenceStates[inspectorHash] = "stoppedDL"
    refDlSpeed = 300
    refUpSpeed = 500
    assertMatches(try await backend.getSessionStats(), expectedStats())

    await backend.updateProfile(makeQBitProfile(host: otherHost, username: "", password: ""))
    let inspected = try await backend.getTorrentDelta(target: .ids([inspID]))
    #expect(inspected.torrents.map(\.id) == [inspID])
    referenceStates = [inspectorHash: "uploading"]
    assertMatches(try await backend.getSessionStats(), expectedStats())
  }

  @Test("Per-RID sessionStats stay isolated across overlapping tracker probes")
  func testSessionStatsIsolatedPerRidAcrossOverlappingTrackerProbes() async throws {
    actor SyncCounter {
      var count = 0
      func next() -> Int {
        count += 1
        return count
      }
    }

    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)
    let counter = SyncCounter()
    let probeStarted = AsyncSignal()
    let probeGate = AsyncGate()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let step = await counter.next()
        switch step {
        case 1:
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hashA)": {"name": "A", "state": "stoppedUP"},
                  "\(hashB)": {"name": "B", "state": "uploading"}
                },
                "server_state": {"dl_info_speed": 0, "up_info_speed": 100}
              }
              """
          )
        case 2:
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 2,
                "torrents": {
                  "\(hashA)": {
                    "state": "uploading",
                    "tracker": "",
                    "trackers_count": 1
                  }
                },
                "server_state": {"up_info_speed": 200}
              }
              """
          )
        default:
          return makeQBitJSONResponse(
            url: url,
            json: """
              {
                "rid": 3,
                "torrents": {
                  "\(hashA)": {"state": "stoppedUP"},
                  "\(hashB)": {"state": "stoppedUP"}
                },
                "server_state": {"up_info_speed": 300}
              }
              """
          )
        }
      }
      if url.path.hasSuffix("/torrents/trackers") {
        await probeStarted.signal()
        await probeGate.wait()
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let initial = try await backend.getTorrentDelta(target: .all)
    #expect(initial.sessionStats?.torrentCount == 2)
    #expect(initial.sessionStats?.pausedTorrentCount == 1)
    #expect(initial.sessionStats?.activeTorrentCount == 1)
    #expect(initial.sessionStats?.uploadSpeed == 100)

    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        let sync2 = try await backend.getRecentlyActiveTorrents()
        #expect(sync2.sessionStats?.torrentCount == 2)
        #expect(sync2.sessionStats?.pausedTorrentCount == 0)
        #expect(sync2.sessionStats?.activeTorrentCount == 2)
        #expect(sync2.sessionStats?.uploadSpeed == 200)
      }
      group.addTask {
        await probeStarted.wait()
        try Task.checkCancellation()
        let sync3 = try await backend.getRecentlyActiveTorrents()
        #expect(sync3.sessionStats?.torrentCount == 2)
        #expect(sync3.sessionStats?.pausedTorrentCount == 2)
        #expect(sync3.sessionStats?.activeTorrentCount == 0)
        #expect(sync3.sessionStats?.uploadSpeed == 300)
        await probeGate.open()
      }
      group.addTask {
        // Guard against deadlock, allowing for simulator contention while both syncs run.
        try await Task.sleep(for: .seconds(120))
        throw URLError(.timedOut)
      }

      // Both syncs must finish before the deadline. Cancellation alone can't
      // release a task already suspended on either checked continuation.
      do {
        try await group.next()
        try await group.next()
        group.cancelAll()
      } catch {
        group.cancelAll()
        await probeStarted.signal()
        await probeGate.open()
        throw error
      }
    }
  }

  @Test("Idle poll counts stay O(1) for 1,000 vs 10,000 cached torrents")
  func testIdlePollLatencyIndependentOfCacheSize() async throws {
    func makeFullSyncData(count: Int) -> Data {
      var entries: [String] = []
      entries.reserveCapacity(count)
      for index in 0..<count {
        let hash = String(format: "%040x", index + 1)
        let state = index.isMultiple(of: 2) ? "stoppedUP" : "uploading"
        entries.append("\"\(hash)\":{\"name\":\"t\(index)\",\"state\":\"\(state)\"}")
      }
      let joined = entries.joined(separator: ",")
      let json = """
        {"rid":1,"full_update":true,"torrents":{\(joined)},\
        "server_state":{"dl_info_speed":0,"up_info_speed":100}}
        """
      return Data(json.utf8)
    }

    func measureIdlePollMedianNs(cacheSize: Int) async throws -> UInt64 {
      let fullData = makeFullSyncData(count: cacheSize)
      let idleData = Data(#"{"rid":2,"server_state":{"up_info_speed":200}}"#.utf8)
      let isInitial = LockedFlag(true)

      let transport = AsyncQBitTransport { request in
        let url = try #require(request.url)
        let response = makeQBitHTTPResponse(url: url, statusCode: 200)
        if isInitial.consumeIfTrue() {
          return (fullData, response)
        }
        return (idleData, response)
      }

      let backend = QBittorrentBackend(
        profile: makeQBitProfile(username: "", password: ""),
        transport: transport
      )
      let initial = try await backend.getTorrentDelta(target: .all)
      #expect(initial.sessionStats?.torrentCount == cacheSize)
      #expect(initial.sessionStats?.pausedTorrentCount == cacheSize / 2)
      #expect(initial.sessionStats?.activeTorrentCount == cacheSize / 2)

      // Warm-up polls
      for _ in 0..<5 {
        _ = try await backend.getRecentlyActiveTorrents()
      }

      let clock = ContinuousClock()
      var samples: [UInt64] = []
      samples.reserveCapacity(25)
      for _ in 0..<25 {
        let start = clock.now
        let delta = try await backend.getRecentlyActiveTorrents()
        let elapsed = start.duration(to: clock.now)
        let comps = elapsed.components
        let ns =
          UInt64(max(0, comps.seconds)) * 1_000_000_000 + UInt64(max(0, comps.attoseconds))
          / 1_000_000_000
        samples.append(ns)
        #expect(delta.torrents.isEmpty)
        #expect(delta.sessionStats?.torrentCount == cacheSize)
        #expect(delta.sessionStats?.pausedTorrentCount == cacheSize / 2)
        #expect(delta.sessionStats?.activeTorrentCount == cacheSize / 2)
        #expect(delta.sessionStats?.uploadSpeed == 200)
      }
      samples.sort()
      return samples[samples.count / 2]
    }

    let smallMedianNs = try await measureIdlePollMedianNs(cacheSize: 1_000)
    let largeMedianNs = try await measureIdlePollMedianNs(cacheSize: 10_000)
    let boundNs = max(smallMedianNs * 4, 2_000_000)
    #expect(
      largeMedianNs <= boundNs,
      "10k idle poll median (\(largeMedianNs)ns) > \(boundNs)ns (1k: \(smallMedianNs)ns)"
    )
  }

  @Test("403 re-auth triggers login when authGeneration advanced and authenticatedEpoch is nil")
  func forbidden403ReloginsWhenAuthGenerationAdvancedAndUnauthenticated() async throws {
    let loginCount = LockedIntBox()
    let requestACookies = LockedStringList()
    let requestAGate = QBitAsyncGate()
    let requestAFirstEntered = LockedCounter()
    let requestBRefreshed = AsyncSignal()
    let requestCFailedLogin = AsyncSignal()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      let cookie = request.value(forHTTPHeaderField: "Cookie")

      if url.path.hasSuffix("/auth/login") {
        let attempt = loginCount.increment()
        if attempt == 1 {
          return (
            Data("Ok.".utf8),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 200,
              headers: ["Set-Cookie": "SID=sid-1; path=/"]
            )
          )
        }
        if attempt == 2 {
          // Request C's re-login fails, leaving activeLoginHandshake = nil and
          // authenticatedEpoch = nil while authGeneration remains at 2.
          await requestCFailedLogin.signal()
          return (Data("boom".utf8), makeQBitHTTPResponse(url: url, statusCode: 500))
        }
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=sid-3; path=/"]
          )
        )
      }

      if url.path.hasSuffix("/transfer/info") {
        requestACookies.append(cookie ?? "<nil>")
        if requestAFirstEntered.value == 0 {
          requestAFirstEntered.increment()
          await requestAGate.signalEnteredAndWait()
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        guard cookie == "SID=sid-3" else {
          return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
        }
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed": 100, "up_info_speed": 200, "connection_status": "connected"}"#
        )
      }

      if url.path.hasSuffix("/app/preferences") {
        return makeQBitJSONResponse(url: url, json: "{}")
      }

      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }

      if url.path.hasSuffix("/app/version") {
        // Refresh cookie to sid-2 so authGeneration advances from 1 to 2.
        await requestBRefreshed.signal()
        return (
          Data("5.0.0".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=sid-2; path=/"]
          )
        )
      }

      if url.path.hasSuffix("/torrents/info") {
        return (Data("Forbidden".utf8), makeQBitHTTPResponse(url: url, statusCode: 403))
      }

      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "admin", password: "secret"),
      transport: transport
    )

    // Request A logs in with sid-1 (authGeneration = 1) and blocks in transfer/info.
    let taskA = Task { try await backend.portTest() }
    await requestAGate.waitUntilEntered()

    // Request B refreshes cookie to sid-2 (authGeneration = 2).
    _ = try await backend.getSession(timeout: 5)
    await requestBRefreshed.wait()

    // Request C hits 403 on authGeneration = 2, clears authenticatedEpoch = nil,
    // and its login fails with HTTP 500.
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await backend.getFleetTorrentSummaries()
    }
    await requestCFailedLogin.wait()
    #expect(await backend.activeSessionCookie == nil)

    // Release Request A so it receives 403 with sentAuthGeneration = 1 != authGeneration = 2.
    await requestAGate.open()
    let portOpen = try await taskA.value
    #expect(portOpen == true)
    #expect(requestACookies.values == ["SID=sid-1", "SID=sid-3"])
    #expect(loginCount.value == 3)
    #expect(await backend.activeSessionCookie?.value == "sid-3")
  }

  @Test("clearSession prevents stale executeLogin from reviving cleared session cookie")
  func clearSessionPreventsStaleExecuteLoginCookieRevival() async throws {
    let loginCount = LockedIntBox()
    let loginGate = QBitAsyncGate()
    let transferCookies = LockedStringList()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        let attempt = loginCount.increment()
        if attempt == 1 {
          await loginGate.signalEnteredAndWait()
          return (
            Data("Ok.".utf8),
            makeQBitHTTPResponse(
              url: url,
              statusCode: 200,
              headers: ["Set-Cookie": "SID=stale-sid; path=/"]
            )
          )
        }
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=fresh-sid; path=/"]
          )
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        transferCookies.append(request.value(forHTTPHeaderField: "Cookie") ?? "<nil>")
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed": 0, "up_info_speed": 0, "connection_status": "connected"}"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "admin", password: "secret"),
      transport: transport
    )

    let loginTask = Task { try await backend.portTest() }
    await loginGate.waitUntilEntered()
    await backend.clearSession()
    await loginGate.open()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await loginTask.value
    }
    #expect(await backend.activeSessionCookie == nil)

    let portOpen = try await backend.portTest()
    #expect(portOpen == true)
    #expect(loginCount.value == 2)
    #expect(transferCookies.values == ["SID=fresh-sid"])
    #expect(await backend.activeSessionCookie?.value == "fresh-sid")
  }

  @Test("getSession rejects split-epoch profile switch across async let sub-requests")
  func getSessionRejectsSplitEpochProfileSwitch() async throws {
    let serverBRequests = LockedStringList()
    let prefsCompleted = AsyncSignal()
    let backendBox = BackendBox()
    defer { backendBox.set(nil) }

    let profileA = makeQBitProfile(port: 8080, username: "", password: "")
    let profileB = makeQBitProfile(port: 9090, username: "", password: "")

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.port == 9090 {
        serverBRequests.append(url.path)
        return (Data("1".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/preferences") {
        await prefsCompleted.signal()
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dht": false, "pex": false, "lsd": false, "save_path": "/a"}"#
        )
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: profileA,
      transport: transport,
      beforeRequestSnapshot: { endpoint in
        guard endpoint == "transfer/speedLimitsMode" else { return }
        await prefsCompleted.wait()
        await backendBox.get()?.updateProfile(profileB)
      },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )
    backendBox.set(backend)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await backend.getSession(timeout: 5)
    }
    #expect(serverBRequests.values.isEmpty)
  }

  @Test("getSession and setSession preserve disk_cache and bittorrent_protocol modes losslessly")
  func sessionPreservesAutomaticDiskCacheAndProtocolModes() async throws {
    final class StateBox: @unchecked Sendable {
      private let lock = NSLock()
      var prefs: [String: Any] = [
        "save_path": "/downloads",
        "dht": false,
        "pex": false,
        "lsd": false,
        "disk_cache": -1,
        "bittorrent_protocol": 2,
        "incomplete_files_ext": false,
      ]
      var sentPayloads: [[String: Any]] = []

      func readPrefsJSON() -> String {
        lock.withLock {
          let data = (try? JSONSerialization.data(withJSONObject: prefs)) ?? Data("{}".utf8)
          return String(data: data, encoding: .utf8) ?? "{}"
        }
      }

      func setPrefs(_ updates: [String: Any]) {
        lock.withLock {
          sentPayloads.append(updates)
          for (key, value) in updates {
            prefs[key] = value
          }
        }
      }

      func payloads() -> [[String: Any]] {
        lock.withLock { sentPayloads }
      }
    }

    let box = StateBox()
    let transport = MockQBitTransport { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/preferences") {
        return makeQBitJSONResponse(url: url, json: box.readPrefsJSON())
      }
      if url.path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.2.2".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.4".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/setPreferences") {
        let bodyString = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let form = parseFormBody(bodyString)
        let rawJSON = try #require(form["json"])
        let parsed =
          try JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as? [String: Any]
        box.setPrefs(try #require(parsed))
        return (Data(), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      return makeQBitJSONResponse(url: url, json: "{}")
    }
    let backend = QBittorrentBackend(
      profile: makeQBitProfile(port: 8080, username: "", password: ""),
      transport: transport
    )

    // 1. Decode automatic disk cache (-1) and uTP-only protocol (2).
    let initial = try await backend.getSession()
    #expect(initial.diskCacheAutomatic == true)
    #expect(initial.cacheSizeMB == 0)
    #expect(initial.bittorrentProtocol == BittorrentTransportProtocol.utpOnly)
    #expect(initial.utpEnabled == true)
    #expect(initial.renamePartialFiles == false)

    // 2. Unrelated save omits disk_cache and bittorrent_protocol.
    try await backend.setSession(SessionUpdate(renamePartialFiles: true))
    let unrelatedPayload = try #require(box.payloads().last)
    #expect(unrelatedPayload["incomplete_files_ext"] as? Bool == true)
    #expect(unrelatedPayload["disk_cache"] == nil)
    #expect(unrelatedPayload["bittorrent_protocol"] == nil)

    // 3. Explicit disk cache edits: -1 -> 0 -> 32 -> -1.
    try await backend.setSession(SessionUpdate(cacheSizeMB: 0, diskCacheAutomatic: false))
    let zeroCachePayload = try #require(box.payloads().last)
    #expect(zeroCachePayload["disk_cache"] as? Int == 0)
    let zeroCacheSession = try await backend.getSession()
    #expect(zeroCacheSession.diskCacheAutomatic == false)
    #expect(zeroCacheSession.cacheSizeMB == 0)

    try await backend.setSession(SessionUpdate(cacheSizeMB: 32, diskCacheAutomatic: false))
    let explicitCachePayload = try #require(box.payloads().last)
    #expect(explicitCachePayload["disk_cache"] as? Int == 32)
    let explicitCacheSession = try await backend.getSession()
    #expect(explicitCacheSession.diskCacheAutomatic == false)
    #expect(explicitCacheSession.cacheSizeMB == 32)

    try await backend.setSession(SessionUpdate(diskCacheAutomatic: true))
    let autoCachePayload = try #require(box.payloads().last)
    #expect(autoCachePayload["disk_cache"] as? Int == -1)
    let autoCacheSession = try await backend.getSession()
    #expect(autoCacheSession.diskCacheAutomatic == true)
    #expect(autoCacheSession.cacheSizeMB == 0)

    // 4. Explicit protocol edits: 2 -> 1 -> 0 -> 2.
    try await backend.setSession(SessionUpdate(bittorrentProtocol: .tcpOnly))
    let tcpOnlyPayload = try #require(box.payloads().last)
    #expect(tcpOnlyPayload["bittorrent_protocol"] as? Int == 1)
    let tcpOnlySession = try await backend.getSession()
    #expect(tcpOnlySession.bittorrentProtocol == BittorrentTransportProtocol.tcpOnly)
    #expect(tcpOnlySession.utpEnabled == false)

    try await backend.setSession(SessionUpdate(bittorrentProtocol: .tcpAndUTP))
    let bothPayload = try #require(box.payloads().last)
    #expect(bothPayload["bittorrent_protocol"] as? Int == 0)
    let bothSession = try await backend.getSession()
    #expect(bothSession.bittorrentProtocol == BittorrentTransportProtocol.tcpAndUTP)
    #expect(bothSession.utpEnabled == true)

    try await backend.setSession(SessionUpdate(bittorrentProtocol: .utpOnly))
    let utpOnlyPayload = try #require(box.payloads().last)
    #expect(utpOnlyPayload["bittorrent_protocol"] as? Int == 2)
    let utpOnlySession = try await backend.getSession()
    #expect(utpOnlySession.bittorrentProtocol == BittorrentTransportProtocol.utpOnly)
    #expect(utpOnlySession.utpEnabled == true)

    // 5. Legacy utpEnabled-only calls continue mapping true->0 and false->1.
    try await backend.setSession(SessionUpdate(utpEnabled: false))
    #expect(box.payloads().last?["bittorrent_protocol"] as? Int == 1)
    try await backend.setSession(SessionUpdate(utpEnabled: true))
    #expect(box.payloads().last?["bittorrent_protocol"] as? Int == 0)

    // 6. Conflicting or incomplete diskCacheAutomatic updates fail loudly.
    let payloadCountBeforeInvalid = box.payloads().count
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setSession(SessionUpdate(diskCacheAutomatic: false))
    }
    await #expect(throws: TransmissionRPCError.self) {
      try await backend.setSession(SessionUpdate(cacheSizeMB: 32, diskCacheAutomatic: true))
    }
    #expect(box.payloads().count == payloadCountBeforeInvalid)
  }

  @Test("getFleetTelemetry rejects split-epoch profile switch across async let sub-requests")
  func getFleetTelemetryRejectsSplitEpochProfileSwitch() async throws {
    let serverBRequests = LockedStringList()
    let transferCompleted = AsyncSignal()
    let backendBox = BackendBox()
    defer { backendBox.set(nil) }

    let profileA = makeQBitProfile(port: 8080, username: "", password: "")
    let profileB = makeQBitProfile(port: 9090, username: "", password: "")

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.port == 9090 {
        serverBRequests.append(url.path)
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/transfer/info") {
        await transferCompleted.signal()
        return makeQBitJSONResponse(
          url: url,
          json: #"{"dl_info_speed": 100, "up_info_speed": 200}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return makeQBitJSONResponse(url: url, json: "[]")
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: profileA,
      transport: transport,
      beforeRequestSnapshot: { endpoint in
        guard endpoint == "torrents/info" else { return }
        await transferCompleted.wait()
        await backendBox.get()?.updateProfile(profileB)
      },
      retrySleep: { try await Task.sleep(nanoseconds: $0) }
    )
    backendBox.set(backend)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await backend.getFleetTelemetry(timeout: 5)
    }
    #expect(serverBRequests.values.isEmpty)
  }

  @Test("addTorrent 404 retry aborts with profileChanged on profile switch during sleep")
  func addTorrent404RetryAbortsOnProfileSwitch() async throws {
    let serverBRequests = LockedStringList()
    let sleepGate = QBitAsyncGate()
    let sleepCount = LockedIntBox()
    let prioAttemptsOnA = LockedIntBox()

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.port == 9090 {
        serverBRequests.append(url.path)
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/add") {
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1}]"#
        )
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        prioAttemptsOnA.increment()
        return (Data("Not Found".utf8), makeQBitHTTPResponse(url: url, statusCode: 404))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let profileA = makeQBitProfile(port: 8080, username: "", password: "")
    let profileB = makeQBitProfile(port: 9090, username: "", password: "")
    let backend = QBittorrentBackend(
      profile: profileA,
      transport: transport,
      beforeRequestSnapshot: nil,
      retrySleep: { _ in
        sleepCount.increment()
        await sleepGate.signalEnteredAndWait()
      }
    )

    let infoDict = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineee"
        + "4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e").utf8
    )
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))

    let addTask = Task {
      try await backend.addTorrent(
        metainfoBase64: torrentBytes.base64EncodedString(),
        downloadDir: "/downloads",
        paused: false,
        labels: [],
        filesUnwanted: [0]
      )
    }

    await sleepGate.waitUntilEntered()
    await backend.updateProfile(profileB)
    await sleepGate.open()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await addTask.value
    }
    #expect(prioAttemptsOnA.value == 1)
    #expect(sleepCount.value == 1)
    #expect(serverBRequests.values.isEmpty)
  }

  @Test("addTorrent v2 404 fallback and post-filePrio start abort on profile switch")
  func addTorrentV2FallbackAndStartAbortOnProfileSwitch() async throws {
    let profileA = makeQBitProfile(port: 8080, username: "", password: "")
    let profileB = makeQBitProfile(port: 9090, username: "", password: "")

    // Case 1: Pure v2 64-char hash exhausts 404 retries, then profile switches
    // before the truncated 40-char fallback.
    let v2ServerBRequests = LockedStringList()
    let v2BackendBox = BackendBox()
    defer { v2BackendBox.set(nil) }
    let v2FullHash404Count = LockedIntBox()

    let infoV2 = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineee"
        + "12:meta versioni2e4:name2:v212:piece lengthi16384ee").utf8
    )
    var v2Bytes = Data("d4:info".utf8)
    v2Bytes.append(infoV2)
    v2Bytes.append(Data("e".utf8))
    let parsedV2 = try TorrentFileParser.parse(data: v2Bytes)
    let fullV2Hash = try #require(parsedV2.infoHash)
    #expect(fullV2Hash.count == 64)

    let v2Transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.port == 9090 {
        v2ServerBRequests.append(url.path)
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/add") {
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1}]"#
        )
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        v2FullHash404Count.increment()
        return (Data("Not Found".utf8), makeQBitHTTPResponse(url: url, statusCode: 404))
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let v2Backend = QBittorrentBackend(
      profile: profileA,
      transport: v2Transport,
      beforeRequestSnapshot: { endpoint in
        if endpoint == "torrents/files", v2FullHash404Count.value == 3 {
          await v2BackendBox.get()?.updateProfile(profileB)
        }
      },
      retrySleep: { _ in }
    )
    v2BackendBox.set(v2Backend)

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await v2Backend.addTorrent(
        metainfoBase64: v2Bytes.base64EncodedString(),
        downloadDir: "/downloads",
        paused: false,
        labels: [],
        filesUnwanted: [0]
      )
    }
    #expect(v2FullHash404Count.value == 3)
    #expect(v2ServerBRequests.values.isEmpty)

    // Case 2: filePrio succeeds on Server A, profile switches before torrents/start.
    let startServerBRequests = LockedStringList()
    let startBackendBox = BackendBox()
    defer { startBackendBox.set(nil) }
    let startTransport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      if url.port == 9090 {
        startServerBRequests.append(url.path)
        return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("5.0.0".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
      }
      if url.path.hasSuffix("/torrents/files") {
        return makeQBitJSONResponse(
          url: url,
          json: #"[{"index":0,"name":"f0.bin","size":10,"progress":0,"priority":1}]"#
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let startBackend = QBittorrentBackend(
      profile: profileA,
      transport: startTransport,
      beforeRequestSnapshot: { endpoint in
        if endpoint == "torrents/start" {
          await startBackendBox.get()?.updateProfile(profileB)
        }
      },
      retrySleep: { _ in }
    )
    startBackendBox.set(startBackend)

    let infoDict = Data(
      ("d5:filesld6:lengthi10e4:pathl6:f0.bineee"
        + "4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e").utf8
    )
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await startBackend.addTorrent(
        metainfoBase64: torrentBytes.base64EncodedString(),
        downloadDir: "/downloads",
        paused: false,
        labels: [],
        filesUnwanted: [0]
      )
    }
    #expect(startServerBRequests.values.isEmpty)
  }

  @Test("Invalidated single-flight login waiter does not retry login after leader cancellation")
  func invalidatedSingleFlightLoginWaiterDoesNotRetryLoginAfterLeaderCancellation() async throws {
    let loginEntered = AsyncStream<Void>.makeStream()
    let loginRelease = AsyncStream<Void>.makeStream()
    let waiterQueued = AsyncStream<Void>.makeStream()
    let recordedPaths = LockedStringList()
    let allowed = LockedBoolBox(true)

    let transport = AsyncQBitTransport { request in
      let url = try #require(request.url)
      recordedPaths.append(url.path)
      if url.path.hasSuffix("/auth/login") {
        loginEntered.continuation.yield()
        loginEntered.continuation.finish()
        var iterator = loginRelease.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        return (
          Data("Ok.".utf8),
          makeQBitHTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=test; Path=/"]
          )
        )
      }
      return (Data(), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let profile = ServerProfile(
      name: "qBit",
      host: "127.0.0.1",
      port: 8081,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let backend = QBittorrentBackend(
      profile: profile,
      transport: transport,
      beforeRequestSnapshot: nil,
      onLoginWaiterQueued: {
        waiterQueued.continuation.yield()
        waiterQueued.continuation.finish()
      },
      retrySleep: { _ in }
    )

    let leaderTask = Task {
      try await backend.editCategory(name: "Books", savePath: "/first")
    }

    var loginEnteredIterator = loginEntered.stream.makeAsyncIterator()
    _ = await loginEnteredIterator.next()

    let waiterTask = Task {
      try await BackendProfileBinding.withSubmissionCheck({ allowed.value }) {
        try await backend.editCategory(name: "Books", savePath: "/second")
      }
    }

    var waiterQueuedIterator = waiterQueued.stream.makeAsyncIterator()
    _ = await waiterQueuedIterator.next()

    allowed.set(false)
    leaderTask.cancel()
    loginRelease.continuation.yield()
    loginRelease.continuation.finish()

    await #expect(throws: CancellationError.self) {
      try await leaderTask.value
    }
    do {
      try await waiterTask.value
      Issue.record("Expected TransmissionRPCError.profileChanged for invalidated waiter")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }

    let loginCount = recordedPaths.values.filter { $0.hasSuffix("/auth/login") }.count
    let editCount = recordedPaths.values.filter { $0.hasSuffix("/torrents/editCategory") }.count
    #expect(loginCount == 1)
    #expect(editCount == 0)
  }
}

private final class LockedBoolBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Bool

  init(_ initial: Bool) {
    self.storage = initial
  }

  var value: Bool {
    lock.withLock { storage }
  }

  func set(_ value: Bool) {
    lock.withLock { storage = value }
  }
}

private final class BackendBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: QBittorrentBackend?

  func get() -> QBittorrentBackend? {
    lock.withLock { storage }
  }

  func set(_ value: QBittorrentBackend?) {
    lock.withLock { storage = value }
  }
}

private final class LockedStringList: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String] = []

  var values: [String] {
    lock.withLock { storage }
  }

  func append(_ value: String) {
    lock.withLock { storage.append(value) }
  }
}

private final class LockedIntBox: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Int

  init(_ initial: Int = 0) {
    self.storage = initial
  }

  var value: Int {
    lock.withLock { storage }
  }

  func set(_ newValue: Int) {
    lock.withLock { storage = newValue }
  }

  @discardableResult
  func increment() -> Int {
    lock.withLock {
      storage += 1
      return storage
    }
  }
}

private final class AsyncQBitTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private actor QBitAsyncGate {
  private var entered = false
  private var isOpen = false
  private var enterWaiter: CheckedContinuation<Void, Never>?
  private var gateWaiter: CheckedContinuation<Void, Never>?

  func signalEnteredAndWait() async {
    entered = true
    enterWaiter?.resume()
    enterWaiter = nil
    if !isOpen {
      await withCheckedContinuation { continuation in
        gateWaiter = continuation
      }
    }
  }

  func waitUntilEntered() async {
    if !entered {
      await withCheckedContinuation { continuation in
        enterWaiter = continuation
      }
    }
  }

  func open() {
    isOpen = true
    gateWaiter?.resume()
    gateWaiter = nil
  }
}

private final class LockedCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var storage = 0

  var value: Int {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func increment() {
    lock.lock()
    storage += 1
    lock.unlock()
  }

  func reset() {
    lock.lock()
    storage = 0
    lock.unlock()
  }

  func incrementAndGet() -> Int {
    lock.lock()
    defer { lock.unlock() }
    storage += 1
    return storage
  }
}

private final class LockedHeaderCapture: @unchecked Sendable {
  private let lock = NSLock()
  private var storedOrigin: String?
  private var storedReferer: String?

  var origin: String? {
    lock.lock()
    defer { lock.unlock() }
    return storedOrigin
  }

  var referer: String? {
    lock.lock()
    defer { lock.unlock() }
    return storedReferer
  }

  func record(origin: String?, referer: String?) {
    lock.lock()
    storedOrigin = origin
    storedReferer = referer
    lock.unlock()
  }
}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Bool

  init(_ initial: Bool = false) {
    self.storage = initial
  }

  var value: Bool {
    lock.withLock { storage }
  }

  func set(_ newValue: Bool) {
    lock.withLock { storage = newValue }
  }

  func consumeIfTrue() -> Bool {
    lock.withLock {
      guard storage else { return false }
      storage = false
      return true
    }
  }
}

private final class LockedString: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: String

  init(_ initial: String) {
    self.storage = initial
  }

  var value: String {
    lock.withLock { storage }
  }

  func set(_ newValue: String) {
    lock.withLock { storage = newValue }
  }
}

private actor AsyncSignal {
  private var signaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    signaled = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if signaled { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

private actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    for waiter in pending {
      waiter.resume()
    }
  }

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }
}

extension QBittorrentBackend {
  fileprivate func hasCachedTrackers(for hash: String) -> Bool {
    cache.trackersByHash[hash] != nil
  }

  fileprivate func cachedSnapshotStateForTesting(hash: String) -> (
    trackersCount: Int?, state: String?, pausedCount: Int
  ) {
    let snap = cache.torrentsByHash[hash]
    return (snap?.trackersCount, snap?.state, cache.pausedTorrentCount)
  }
}
