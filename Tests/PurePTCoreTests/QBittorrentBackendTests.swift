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
      httpShouldHandleCookies: request.httpShouldHandleCookies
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
}
