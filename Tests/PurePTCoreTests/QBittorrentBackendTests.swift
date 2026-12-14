import Foundation
import PurePTCore
import Testing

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
  private var handler: @Sendable (URLRequest, [RecordedRequest]) throws -> (Data, HTTPURLResponse)

  init(
    handler: @escaping @Sendable (URLRequest, [RecordedRequest]) throws -> (Data, HTTPURLResponse)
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
    return try handler(request, snapshot)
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
  username: String = "admin",
  password: String = "secret"
) -> ServerProfile {
  ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    rpcPath: rpcPath,
    useHTTPS: false,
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
      return (Data("Fails.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let backend1 = QBittorrentBackend(profile: makeQBitProfile(), transport: badAuthTransport)
    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await backend1.portTest()
    }

    let banTransport = MockQBitTransport { request, _ in
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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

  @Test("Inspector enrichment filters pseudo-trackers and builds TorrentPieceMap")
  func inspectorEnrichmentAndPseudoTrackers() async throws {
    let hash = String(repeating: "d", count: 40)
    let transport = MockQBitTransport { request, _ in
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      let url = request.url ?? URL(string: "http://127.0.0.1:8080")!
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
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let id = TorrentID(hash)

    // Minimal valid bencoded .torrent (d4:infod4:name4:test12:piece lengthi16384e6:pieces20:...ee)
    let infoDict = Data("d4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e".utf8)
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
                  "tracker": "https://second.example.org/announce"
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
              {"url":"https://second.example.org/announce","status":3,"tier":1,"msg":""}
            ]
            """
        )
      }
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }
    let uninspectedBackend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: uninspectedTransport
    )
    let uninspectedDelta = try await uninspectedBackend.getTorrentDelta(target: .all)
    let syntheticID = try #require(uninspectedDelta.torrents.first?.trackerStats.first?.id)
    try await uninspectedBackend.setTorrentTrackers(
      ids: [id],
      update: TorrentTrackerUpdate(trackerRemove: [syntheticID])
    )
    let removeReq = try #require(
      uninspectedTransport.requests().first { $0.path.hasSuffix("/torrents/removeTrackers") }
    )
    let removeBody = removeReq.bodyString
    #expect(removeBody.contains("second.example.org"))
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
      return (Data("Ok.".utf8), makeQBitHTTPResponse(url: url, statusCode: 200))
    }

    let backend = QBittorrentBackend(
      profile: makeQBitProfile(username: "", password: ""),
      transport: transport
    )
    let infoV1 = Data("d4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e".utf8)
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
    let infoV2 = Data("d12:meta versioni2e4:name2:v212:piece lengthi16384ee".utf8)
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
