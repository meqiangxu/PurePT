import Foundation
import PurePTCore
import Testing

private final class Issue261QBitTransport: RPCTransport, @unchecked Sendable {
  struct RecordedRequest: Sendable {
    let path: String
    let body: String
  }

  private let lock = NSLock()
  private var recorded: [RecordedRequest] = []

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    lock.withLock {
      recorded.append(RecordedRequest(path: url.path, body: body))
    }
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    )

    if url.path.hasSuffix("/app/preferences") {
      let json = """
        {
          "dht": false,
          "pex": false,
          "lsd": false,
          "save_path": "/downloads",
          "alt_dl_limit": 0,
          "alt_up_limit": 0
        }
        """
      return (Data(json.utf8), response)
    }
    if url.path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), response)
    }
    if url.path.hasSuffix("/app/version") {
      return (Data("v5.0.0".utf8), response)
    }
    if url.path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), response)
    }
    return (Data("Ok.".utf8), response)
  }

  var requests: [RecordedRequest] {
    lock.withLock { recorded }
  }
}

private func makeIssue261HTTPResponse(
  url: URL,
  statusCode: Int = 200
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: [
        "Content-Type": "application/json",
        "X-Transmission-Session-Id": "session-261",
      ]
    )
  )
}

private func makeIssue261SessionResponse(
  url: URL,
  rpcVersion: Int,
  dhtEnabled: Bool = false,
  pexEnabled: Bool = false,
  lpdEnabled: Bool = false
) throws -> (Data, HTTPURLResponse) {
  let json = """
    {
      "result": "success",
      "arguments": {
        "rpc-version": \(rpcVersion),
        "version": "3.00",
        "dht-enabled": \(dhtEnabled),
        "pex-enabled": \(pexEnabled),
        "lpd-enabled": \(lpdEnabled),
        "download-dir": "/downloads"
      }
    }
    """
  return (Data(json.utf8), try makeIssue261HTTPResponse(url: url))
}

private func makeIssue261AddResponse(
  url: URL,
  id: Int = 42,
  hashString: String = "0123456789abcdef0123456789abcdef01234567",
  name: String = "Ubuntu ISO",
  duplicate: Bool = false
) throws -> (Data, HTTPURLResponse) {
  let key = duplicate ? "torrent-duplicate" : "torrent-added"
  let json = """
    {
      "result": "success",
      "arguments": {
        "\(key)": {
          "id": \(id),
          "hashString": "\(hashString)",
          "name": "\(name)"
        }
      }
    }
    """
  return (Data(json.utf8), try makeIssue261HTTPResponse(url: url))
}

private func makeIssue261Service(
  scope: String,
  profile: ServerProfile,
  backend: any TorrentBackend,
  ptSafeModeEnabled: Bool = true
) throws -> (PurePTAutomationService, UserDefaults, String) {
  let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
  let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
  try store.upsertProfile(profile, credentialUpdate: .set)
  store.setSelectedProfileID(profile.id)
  store.setPTSafeModeEnabled(ptSafeModeEnabled)
  let service = PurePTAutomationService(
    store: store,
    backendFactory: { _ in backend }
  )
  return (service, defaults, suiteName)
}

private func makeIssue261TransmissionProfile(name: String = "Seedbox-TR3") -> ServerProfile {
  ServerProfile(
    name: name,
    host: "127.0.0.1",
    port: 9091,
    rpcPath: "/transmission/rpc",
    username: "",
    password: "",
    engine: .transmission
  )
}

private func makeIssue261QBitProfile(name: String = "Seedbox-QB") -> ServerProfile {
  ServerProfile(
    name: name,
    host: "127.0.0.1",
    port: 8080,
    rpcPath: "/api/v2",
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeMinimalTorrentFile() throws -> URL {
  let dir = FileManager.default.temporaryDirectory
    .appendingPathComponent("purept-issue261-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let fileURL = dir.appendingPathComponent("sample.torrent")
  let content =
    "d8:announce19:http://example.com/"
    + "4:infod6:lengthi1024e4:name4:test12:piece lengthi16384e"
    + "6:pieces20:01234567890123456789ee"
  try Data(content.utf8).write(to: fileURL)
  return fileURL
}

@Suite("Issue #261: Transmission RPC v16 post-add label fallback")
struct Issue261AddTorrentLabelFallbackTests {
  private let sampleHash = "0123456789abcdef0123456789abcdef01234567"

  @Test("RPC v16 with PT Safe Mode reuses session-get and applies labels via torrent-set")
  func rpcV16PTSafeModeAppliesLabelsWithoutRedundantSessionGet() async throws {
    let profile = makeIssue261TransmissionProfile()
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 16)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 77, hashString: hash, name: "Debian ISO")
      case "torrent-set":
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v16-pt-safe",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let result = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=Debian",
      paused: false,
      labels: [" linux ", "iso", "linux", ""]
    )

    #expect(result.torrentName == "Debian ISO")
    #expect(!result.isDuplicate)
    #expect(result.ptSafeModeVerified)

    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add", "torrent-set"])

    let addArgs = calls[1].arguments
    #expect(addArgs["labels"] == nil)

    let setArgs = calls[2].arguments
    let setIDs = setArgs["ids"]?.value as? [Int]
    let setLabels = setArgs["labels"]?.value as? [String]
    #expect(setIDs == [77])
    #expect(setLabels == ["linux", "iso"])
  }

  @Test("RPC v16 paused add fetches session once and applies labels via torrent-set")
  func rpcV16PausedAddAppliesLabelsPostAdd() async throws {
    let profile = makeIssue261TransmissionProfile()
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 16)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 88, hashString: hash, name: "Arch ISO")
      case "torrent-set":
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v16-paused",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let result = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=Arch",
      paused: true,
      labels: ["arch", "linux"]
    )

    #expect(result.paused)
    #expect(!result.ptSafeModeVerified)

    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add", "torrent-set"])
    #expect(calls[1].arguments["labels"] == nil)
    #expect((calls[2].arguments["ids"]?.value as? [Int]) == [88])
    #expect((calls[2].arguments["labels"]?.value as? [String]) == ["arch", "linux"])
  }

  @Test("RPC v16 local .torrent file add applies labels via torrent-set")
  func rpcV16TorrentFileAppliesLabelsPostAdd() async throws {
    let fileURL = try makeMinimalTorrentFile()
    defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

    let profile = makeIssue261TransmissionProfile()
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 16)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 91, hashString: hash, name: "test")
      case "torrent-set":
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v16-file",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await service.addTorrent(
      source: fileURL.path,
      paused: false,
      labels: ["movies"]
    )

    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add", "torrent-set"])
    #expect(calls[1].arguments["labels"] == nil)
    #expect((calls[2].arguments["ids"]?.value as? [Int]) == [91])
    #expect((calls[2].arguments["labels"]?.value as? [String]) == ["movies"])
  }

  @Test("RPC v16 duplicate add skips torrent-set to preserve existing labels")
  func rpcV16DuplicateSkipsSetLabels() async throws {
    let profile = makeIssue261TransmissionProfile()
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 16)
      case "torrent-add":
        return try makeIssue261AddResponse(
          url: url,
          id: 55,
          hashString: hash,
          name: "Existing",
          duplicate: true
        )
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v16-duplicate",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let result = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=Existing",
      paused: false,
      labels: ["overwrite-attempt"]
    )

    #expect(result.isDuplicate)
    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add"])
    #expect(calls[1].arguments["labels"] == nil)
  }

  @Test("RPC v16 surfaces post-add setTorrentLabels failure with redaction")
  func rpcV16SetLabelsFailureIsSurfacedAndRedacted() async throws {
    let profile = makeIssue261TransmissionProfile(name: "TR3-Fail")
    let hash = sampleHash
    let secretPasskey = "supersecretpasskey1234567890"
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 16)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 63, hashString: hash, name: "My Torrent")
      case "torrent-set":
        let err = """
          {"result":"label error https://tracker.example/announce?passkey=\(secretPasskey)"}
          """
        return (Data(err.utf8), try makeIssue261HTTPResponse(url: url))
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v16-label-fail",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    do {
      _ = try await service.addTorrent(
        source: "magnet:?xt=urn:btih:\(hash)&dn=MyTorrent",
        paused: false,
        labels: ["linux"]
      )
      Issue.record("Expected labelAssignmentFailed error")
    } catch let error as PurePTAutomationError {
      let message = try #require(error.errorDescription)
      #expect(message.contains("My Torrent"))
      #expect(message.contains("TR3-Fail"))
      #expect(message.contains("failed to assign labels"))
      #expect(!message.contains(secretPasskey))
      if case .labelAssignmentFailed(let serverName, let torrentName, let detail) = error {
        #expect(serverName == "TR3-Fail")
        #expect(torrentName == "My Torrent")
        #expect(!detail.contains(secretPasskey))
      } else {
        Issue.record("Expected .labelAssignmentFailed, got \(error)")
      }
    }
  }

  @Test("RPC v17+ passes labels in torrent-add and skips torrent-set")
  func rpcV17SendsLabelsOnAddAndSkipsSetLabels() async throws {
    let profile = makeIssue261TransmissionProfile(name: "Seedbox-TR4")
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 17)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 12, hashString: hash, name: "TR4 ISO")
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v17",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=TR4",
      paused: false,
      labels: ["linux", "iso"]
    )

    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add"])
    #expect((calls[1].arguments["labels"]?.value as? [String]) == ["linux", "iso"])
  }

  @Test("RPC v15 omits labels on add and skips torrent-set")
  func rpcV15SkipsLabelsEntirely() async throws {
    let profile = makeIssue261TransmissionProfile(name: "Seedbox-TR2")
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "session-get":
        return try makeIssue261SessionResponse(url: url, rpcVersion: 15)
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 19, hashString: hash, name: "Legacy")
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "rpc-v15",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=Legacy",
      paused: false,
      labels: ["linux"]
    )

    let calls = transport.calls
    #expect(calls.map(\.method) == ["session-get", "torrent-add"])
    #expect(calls[1].arguments["labels"] == nil)
  }

  @Test("Transmission paused add with empty labels skips session-get and torrent-set")
  func transmissionPausedEmptyLabelsSkipsSessionGet() async throws {
    let profile = makeIssue261TransmissionProfile()
    let hash = sampleHash
    let transport = CoreMockRPCTransport { _, request, method, _ in
      let url = try #require(request.url)
      switch method {
      case "torrent-add":
        return try makeIssue261AddResponse(url: url, id: 21, hashString: hash, name: "Plain")
      default:
        Issue.record("Unexpected RPC method: \(method)")
        return (
          Data(#"{"result":"success","arguments":{}}"#.utf8), try makeIssue261HTTPResponse(url: url)
        )
      }
    }
    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "tr-paused-no-labels",
      profile: profile,
      backend: client
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(hash)&dn=Plain",
      paused: true,
      labels: ["   ", ""]
    )

    let calls = transport.calls
    #expect(calls.map(\.method) == ["torrent-add"])
  }

  @Test("qBittorrent skips post-add addTags and avoids session-get when paused")
  func qbittorrentSkipsPostAddLabelFallback() async throws {
    let profile = makeIssue261QBitProfile()
    let transport = Issue261QBitTransport()
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let (service, defaults, suiteName) = try makeIssue261Service(
      scope: "qbit-no-fallback",
      profile: profile,
      backend: backend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    _ = try await service.addTorrent(
      source: "magnet:?xt=urn:btih:\(sampleHash)&dn=QBActive",
      paused: false,
      labels: ["linux", "iso"]
    )
    let activePaths = transport.requests.map(\.path)
    #expect(activePaths.contains { $0.hasSuffix("/torrents/add") })
    #expect(!activePaths.contains { $0.hasSuffix("/torrents/addTags") })
    #expect(!activePaths.contains { $0.hasSuffix("/torrents/removeTags") })
    #expect(activePaths.filter { $0.hasSuffix("/app/preferences") }.count == 1)

    let pausedTransport = Issue261QBitTransport()
    let pausedBackend = QBittorrentBackend(profile: profile, transport: pausedTransport)
    let (pausedService, pausedDefaults, pausedSuite) = try makeIssue261Service(
      scope: "qbit-paused-no-session",
      profile: profile,
      backend: pausedBackend
    )
    defer { CoreTestUserDefaults.cleanup(defaults: pausedDefaults, suiteName: pausedSuite) }

    _ = try await pausedService.addTorrent(
      source: "magnet:?xt=urn:btih:\(sampleHash)&dn=QBPaused",
      paused: true,
      labels: ["linux"]
    )
    let pausedPaths = pausedTransport.requests.map(\.path)
    #expect(pausedPaths.contains { $0.hasSuffix("/torrents/add") })
    #expect(!pausedPaths.contains { $0.hasSuffix("/app/preferences") })
    #expect(!pausedPaths.contains { $0.hasSuffix("/torrents/addTags") })
  }
}
