import Foundation
import Testing

@testable import PurePT

private final class MockRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest, Int) throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var requests: [URLRequest] {
    lock.withLock { recordedRequests }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let callIndex: Int = lock.withLock {
      let idx = recordedRequests.count
      recordedRequests.append(request)
      return idx
    }
    return try handler(request, callIndex)
  }
}

@Suite("Transmission RPC Client Tests")
struct TransmissionRPCClientTests {
  private static func makeHTTPResponse(
    statusCode: Int,
    headers: [String: String] = [:]
  ) throws -> HTTPURLResponse {
    let url = try #require(URL(string: "http://127.0.0.1:9091/transmission/rpc"))
    return try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    )
  }

  @Test("409 Session-ID handshake retries and caches token")
  func test409SessionHandshakeAndCaching() async throws {
    let sessionToken = "purept-session-token-42"
    let statsJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "activeTorrentCount": 3,
          "downloadSpeed": 5242880,
          "pausedTorrentCount": 1,
          "torrentCount": 4,
          "uploadSpeed": 1572864,
          "cumulative-stats": {
            "uploadedBytes": 10737418240,
            "downloadedBytes": 5368709120,
            "filesAdded": 12,
            "sessionCount": 5,
            "secondsActive": 86400
          },
          "current-stats": {
            "uploadedBytes": 1073741824,
            "downloadedBytes": 536870912,
            "filesAdded": 2,
            "sessionCount": 1,
            "secondsActive": 3600
          }
        }
      }
      """.utf8
    )

    let transport = MockRPCTransport { request, callIndex in
      if callIndex == 0 {
        #expect(request.value(forHTTPHeaderField: "X-Transmission-Session-Id") == nil)
        return (
          Data(),
          try Self.makeHTTPResponse(
            statusCode: 409,
            headers: ["X-Transmission-Session-Id": sessionToken]
          )
        )
      }
      #expect(request.value(forHTTPHeaderField: "X-Transmission-Session-Id") == sessionToken)
      return (statsJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let stats1 = try await client.getSessionStats()
    #expect(stats1.activeTorrentCount == 3)
    #expect(stats1.downloadSpeed == 5_242_880)
    #expect(stats1.uploadSpeed == 1_572_864)
    #expect(stats1.cumulativeStats.uploadedBytes == 10_737_418_240)
    let cachedToken = await client.currentSessionID
    #expect(cachedToken == sessionToken)
    #expect(transport.requests.count == 2)

    let stats2 = try await client.getSessionStats()
    #expect(stats2.torrentCount == 4)
    #expect(transport.requests.count == 3)
  }

  @Test("HTTP Basic Auth header is sent when configured")
  func testBasicAuthHeaderSentWhenConfigured() async throws {
    let sessionJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "version": "4.0.6",
          "rpc-version": 17,
          "download-dir": "/Volumes/PT/Downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "peer-port": 51413
        }
      }
      """.utf8
    )

    let profile = ServerProfile(
      name: "Remote Mac mini",
      host: "192.168.1.50",
      port: 9091,
      username: "purept",
      password: "secret"
    )

    let transport = MockRPCTransport { request, _ in
      let expectedAuth = "Basic " + Data("purept:secret".utf8).base64EncodedString()
      #expect(request.value(forHTTPHeaderField: "Authorization") == expectedAuth)
      return (sessionJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: profile, transport: transport)
    let config = try await client.getSession()
    #expect(config.version == "4.0.6")
    #expect(config.downloadDir == "/Volumes/PT/Downloads")
    #expect(config.isPTSafe)
    #expect(config.unsafeProtocols.isEmpty)
  }

  @Test("torrent-get parses tracker errors, redacted passkeys, and files")
  func testTorrentGetParsingWithTrackerErrorAndFiles() async throws {
    let torrentJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [
            {
              "id": 7,
              "name": "Ubuntu.24.04.LTS.ISO",
              "status": 6,
              "percentDone": 1.0,
              "totalSize": 6123456789,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 2450000,
              "uploadRatio": 2.35,
              "uploadedEver": 14390123454,
              "downloadedEver": 6123456789,
              "eta": -1,
              "error": 2,
              "errorString": "超过连接数限制！您只可同时从一处下载",
              "downloadDir": "/Users/demo/Downloads",
              "addedDate": 1733300000,
              "isPrivate": true,
              "hashString": "abcdef1234567890",
              "trackerStats": [
                {
                  "id": 0,
                  "announce": "https://tracker.example.com/announce.php?passkey=supersecret123",
                  "scrape": "https://tracker.example.com/scrape.php",
                  "host": "https://tracker.example.com:443",
                  "tier": 0,
                  "lastAnnounceSucceeded": false,
                  "lastAnnounceResult": "超过连接数限制！您只可同时从一处下载",
                  "lastAnnounceTime": 1733301000,
                  "lastAnnouncePeerCount": 0,
                  "nextAnnounceTime": 1733302800,
                  "seederCount": 42,
                  "leecherCount": 3,
                  "downloadCount": 120,
                  "hasAnnounced": true,
                  "announceState": 1
                }
              ],
              "files": [
                {
                  "name": "ubuntu-24.04.iso",
                  "length": 6123456789,
                  "bytesCompleted": 6123456789
                }
              ],
              "fileStats": [
                {
                  "bytesCompleted": 6123456789,
                  "wanted": true,
                  "priority": 0
                }
              ]
            }
          ]
        }
      }
      """.utf8
    )

    let transport = MockRPCTransport { request, _ in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      #expect(body?["method"] as? String == "torrent-get")
      return (torrentJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let torrents = try await client.getTorrents()

    #expect(torrents.count == 1)
    let torrent = try #require(torrents.first)
    #expect(torrent.id == 7)
    #expect(torrent.status == .seed)
    #expect(torrent.hasError)
    #expect(torrent.displayErrorMessage == "超过连接数限制！您只可同时从一处下载")
    #expect(torrent.primaryTrackerHost == "tracker.example.com")
    #expect(
      torrent.trackerStats.first?.redactedAnnounceURL
        == "https://tracker.example.com/announce.php?passkey=REDACTED")
    #expect(torrent.fileEntries.count == 1)
    #expect(torrent.fileEntries.first?.progress == 1.0)
    #expect(torrent.isPrivate)
  }

  @Test("PT Safe Mode sends session-set disabling DHT, PEX, and LPD")
  func testEnforcePTSafeModePayload() async throws {
    let okJSON = Data(#"{"result":"success","arguments":{}}"#.utf8)

    let transport = MockRPCTransport { request, _ in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      #expect(body?["method"] as? String == "session-set")
      let args = body?["arguments"] as? [String: Any]
      #expect(args?["dht-enabled"] as? Bool == false)
      #expect(args?["pex-enabled"] as? Bool == false)
      #expect(args?["lpd-enabled"] as? Bool == false)
      return (okJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    try await client.enforcePTSafeMode()
    #expect(transport.requests.count == 1)
  }

  @Test("torrent-add handles duplicates and HTTP 401 unauthorized")
  func testTorrentAddDuplicateAndUnauthorizedErrors() async throws {
    let duplicateJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrent-duplicate": {
            "id": 99,
            "name": "Existing.Release.mkv",
            "hashString": "deadbeef"
          }
        }
      }
      """.utf8
    )

    let dupTransport = MockRPCTransport { _, _ in
      (duplicateJSON, try Self.makeHTTPResponse(statusCode: 200))
    }
    let dupClient = TransmissionRPCClient(profile: .defaultLocal, transport: dupTransport)
    let result = try await dupClient.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:deadbeef", downloadDir: "/tmp", paused: true)
    #expect(result.isDuplicate)
    #expect(result.id == 99)

    let unauthTransport = MockRPCTransport { _, _ in
      (Data(), try Self.makeHTTPResponse(statusCode: 401))
    }
    let unauthClient = TransmissionRPCClient(profile: .defaultLocal, transport: unauthTransport)
    await #expect(throws: TransmissionRPCError.unauthorized) {
      _ = try await unauthClient.getSession()
    }
  }

  @Test("Bencode parser extracts private PT .torrent metadata")
  func testTorrentFileParserExtractsPrivatePTMetadata() throws {
    func bstr(_ s: String) -> String { "\(s.utf8.count):\(s)" }
    let announce = "https://tracker.example.com/announce"
    let name = "Demo.PT.Sample.mkv"
    let infoDict =
      "d\(bstr("length"))i1073741824e"
      + "\(bstr("name"))\(bstr(name))"
      + "\(bstr("private"))i1ee"
    let bencode = "d\(bstr("announce"))\(bstr(announce))\(bstr("info"))\(infoDict)e"
    let metadata = try TorrentFileParser.parse(data: Data(bencode.utf8))
    #expect(metadata.name == "Demo.PT.Sample.mkv")
    #expect(metadata.totalSize == 1_073_741_824)
    #expect(metadata.fileCount == 1)
    #expect(metadata.trackerHost == "tracker.example.com")
    #expect(metadata.isPrivate)
  }

  @Test("Bencode parser sums multi-file torrent sizes")
  func testTorrentFileParserMultiFile() throws {
    func bstr(_ s: String) -> String { "\(s.utf8.count):\(s)" }
    let announce = "https://tracker.example.com/announce"
    let file1 = "d\(bstr("length"))i1000e\(bstr("path"))l\(bstr("a.mkv"))ee"
    let file2 = "d\(bstr("length"))i2500e\(bstr("path"))l\(bstr("b.srt"))ee"
    let infoDict =
      "d\(bstr("files"))l\(file1)\(file2)e"
      + "\(bstr("name"))\(bstr("Movie.Pack"))"
      + "\(bstr("private"))i1ee"
    let bencode = "d\(bstr("announce"))\(bstr(announce))\(bstr("info"))\(infoDict)e"
    let metadata = try TorrentFileParser.parse(data: Data(bencode.utf8))
    #expect(metadata.name == "Movie.Pack")
    #expect(metadata.totalSize == 3500)
    #expect(metadata.fileCount == 2)
    #expect(metadata.isPrivate)
  }

  @Test("Formatters produce crisp speeds, ratios, and ETAs")
  func testFormatters() {
    #expect(Formatters.speed(0) == "0 B/s")
    #expect(Formatters.compactSpeed(1_572_864) == "1.5 MB/s")
    #expect(Formatters.ratio(-1) == "—")
    #expect(Formatters.ratio(-2) == "∞")
    #expect(Formatters.ratio(2.5) == "2.50")
    #expect(Formatters.eta(-1) == "—")
    #expect(Formatters.eta(3665) == "1h 1m")
    #expect(Formatters.eta(90) == "1m 30s")
  }

  @Test("Control RPC methods send expected Transmission payloads")
  func testControlMethodsAndRemovePayloads() async throws {
    let okJSON = Data(#"{"result":"success","arguments":{}}"#.utf8)
    let transport = MockRPCTransport { _, _ in
      (okJSON, try Self.makeHTTPResponse(statusCode: 200))
    }
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    try await client.startTorrents(ids: [1, 2])
    try await client.stopTorrents(ids: nil)
    try await client.verifyTorrents(ids: [3])
    try await client.reannounceTorrents(ids: [4])
    try await client.removeTorrents(ids: [5], deleteLocalData: true)

    let requests = transport.requests
    #expect(requests.count == 5)

    let methods = try requests.map { req -> String in
      let obj = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
      return obj?["method"] as? String ?? ""
    }
    #expect(
      methods == [
        "torrent-start", "torrent-stop", "torrent-verify", "torrent-reannounce", "torrent-remove",
      ])

    let removeBody =
      try JSONSerialization.jsonObject(with: requests[4].httpBody ?? Data()) as? [String: Any]
    let removeArgs = removeBody?["arguments"] as? [String: Any]
    #expect(removeArgs?["ids"] as? [Int] == [5])
    #expect(removeArgs?["delete-local-data"] as? Bool == true)
  }

  @Test("ServerProfile URL normalization and PT unsafe protocol reporting")
  func testProfileNormalizationAndPTSafetyFlags() {
    let profile = ServerProfile(
      name: "NAS",
      host: "nas.local",
      port: 9443,
      rpcPath: "transmission/rpc",
      useHTTPS: true,
      username: "",
      password: ""
    )
    #expect(profile.rpcURL?.absoluteString == "https://nas.local:9443/transmission/rpc")
    #expect(profile.basicAuthHeaderValue == nil)
    #expect(!profile.isLocal)

    let unsafeConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: true)
    #expect(!unsafeConfig.isPTSafe)
    #expect(unsafeConfig.unsafeProtocols == ["DHT", "LPD"])
  }

  @Test("TorrentFilter categorizes seeding, downloading, active, paused, and errors")
  func testTorrentFilters() {
    let seedingWithError = Torrent(
      id: 1,
      name: "Seed.Err",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 512_000,
      uploadRatio: 1.5,
      uploadedEver: 1500,
      downloadedEver: 1000,
      eta: -1,
      error: 2,
      errorString: "Unregistered torrent",
      downloadDir: "/tmp",
      addedDate: 100
    )
    let pausedClean = Torrent(
      id: 2,
      name: "Paused.OK",
      status: .stopped,
      percentDone: 0.4,
      totalSize: 1000,
      leftUntilDone: 600,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.1,
      uploadedEver: 100,
      downloadedEver: 400,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/tmp",
      addedDate: 200
    )

    let policy = HitAndRunPolicy()
    #expect(TorrentFilter.all.matches(seedingWithError, policy: policy))
    #expect(TorrentFilter.active.matches(seedingWithError, policy: policy))
    #expect(TorrentFilter.seeding.matches(seedingWithError, policy: policy))
    #expect(TorrentFilter.errors.matches(seedingWithError, policy: policy))
    #expect(!TorrentFilter.downloading.matches(seedingWithError, policy: policy))

    #expect(TorrentFilter.paused.matches(pausedClean, policy: policy))
    #expect(!TorrentFilter.active.matches(pausedClean, policy: policy))
    #expect(!TorrentFilter.errors.matches(pausedClean, policy: policy))
  }

  @Test("port-test sends expected payload and parses open, closed, and malformed responses")
  func testPortTestOpenAndClosedResponses() async throws {
    let payloads = [
      Data(#"{"result":"success","arguments":{"port-is-open":true}}"#.utf8),
      Data(#"{"result":"success","arguments":{"port-is-open":false}}"#.utf8),
      Data(#"{"result":"success","arguments":{"port_is_open":true}}"#.utf8),
      Data(#"{"result":"success","arguments":{}}"#.utf8),
      Data(#"{"arguments":{},"result":"Couldn't test port: No Response (0)"}"#.utf8),
    ]

    let transport = MockRPCTransport { request, callIndex in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      #expect(body?["method"] as? String == "port-test")
      return (payloads[callIndex], try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let first = try await client.portTest()
    let second = try await client.portTest()
    let third = try await client.portTest()

    #expect(first)
    #expect(!second)
    #expect(third)

    do {
      _ = try await client.portTest()
      Issue.record("Expected decodingError when port-is-open key is missing")
    } catch TransmissionRPCError.decodingError(let detail) {
      #expect(detail.contains("port-test"))
    }

    do {
      _ = try await client.portTest()
      Issue.record("Expected rpcError when result is non-success with empty arguments")
    } catch TransmissionRPCError.rpcError(let result) {
      #expect(result == "Couldn't test port: No Response (0)")
    }
    #expect(transport.requests.count == 5)
  }

  @Test("free-space parses Transmission 4.x, 3.x, and alternate key payloads and validates path")
  func testGetFreeSpacePayloadsAndValidation() async throws {
    let v4JSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "path": "/Volumes/PT/Movies",
          "size-bytes": 1429365116108,
          "total_size": 4000787030016
        }
      }
      """.utf8
    )
    let v3JSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "path": "/Volumes/PT/Archive",
          "size-bytes": 53687091200
        }
      }
      """.utf8
    )
    let alternateKeysJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "size_bytes": 107374182400,
          "total-size": 500107862016
        }
      }
      """.utf8
    )

    let transport = MockRPCTransport { request, callIndex in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      #expect(body?["method"] as? String == "free-space")
      let args = body?["arguments"] as? [String: Any]
      if callIndex == 0 {
        #expect(args?["path"] as? String == "/Volumes/PT/Movies")
        return (v4JSON, try Self.makeHTTPResponse(statusCode: 200))
      }
      if callIndex == 1 {
        #expect(args?["path"] as? String == "/Volumes/PT/Archive")
        return (v3JSON, try Self.makeHTTPResponse(statusCode: 200))
      }
      #expect(args?["path"] as? String == "/Volumes/PT/TV")
      return (alternateKeysJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let v4Space = try await client.getFreeSpace(path: "  /Volumes/PT/Movies  ")
    #expect(v4Space.path == "/Volumes/PT/Movies")
    #expect(v4Space.sizeBytes == 1_429_365_116_108)
    #expect(v4Space.totalSize == 4_000_787_030_016)
    #expect(v4Space.hasKnownFreeSpace)

    let v3Space = try await client.getFreeSpace(path: "/Volumes/PT/Archive")
    #expect(v3Space.path == "/Volumes/PT/Archive")
    #expect(v3Space.sizeBytes == 53_687_091_200)
    #expect(v3Space.totalSize == nil)

    let altSpace = try await client.getFreeSpace(path: "/Volumes/PT/TV")
    #expect(altSpace.path == "/Volumes/PT/TV")
    #expect(altSpace.sizeBytes == 107_374_182_400)
    #expect(altSpace.totalSize == 500_107_862_016)

    await #expect(throws: TransmissionRPCError.invalidArgument("Path cannot be empty.")) {
      _ = try await client.getFreeSpace(path: "   ")
    }
    #expect(transport.requests.count == 3)
  }

  @Test("FreeSpaceResult computes sufficiency and shortfall accurately")
  func testFreeSpaceSufficiencyAndShortfall() {
    let space = FreeSpaceResult(
      path: "/Volumes/PT/Remux",
      sizeBytes: 50_000_000_000,
      totalSize: 1_000_000_000_000
    )

    #expect(space.hasSufficientSpace(for: 40_000_000_000))
    #expect(space.hasSufficientSpace(for: 50_000_000_000))
    #expect(space.shortfallBytes(for: 50_000_000_000) == 0)

    #expect(!space.hasSufficientSpace(for: 85_000_000_000))
    #expect(space.shortfallBytes(for: 85_000_000_000) == 35_000_000_000)

    let unknownSpace = FreeSpaceResult(path: "/Volumes/PT/Unknown", sizeBytes: -1, totalSize: -1)
    #expect(!unknownSpace.hasKnownFreeSpace)
    #expect(unknownSpace.totalSize == nil)
    #expect(unknownSpace.hasSufficientSpace(for: 85_000_000_000))
    #expect(unknownSpace.shortfallBytes(for: 85_000_000_000) == 0)
  }

  @Test("torrent-get requests and decodes seeding duration, dates, and seeding limit fields")
  func testTorrentGetSeedingTelemetryAndLimits() async throws {
    let torrentJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [
            {
              "id": 11,
              "name": "Linux.Distro.4K.Remux",
              "status": 6,
              "percentDone": 1.0,
              "totalSize": 42949672960,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 500000,
              "uploadRatio": 0.45,
              "uploadedEver": 19327352832,
              "downloadedEver": 42949672960,
              "eta": -1,
              "error": 0,
              "errorString": "",
              "downloadDir": "/Volumes/PT/Media",
              "addedDate": 1733000000,
              "isPrivate": true,
              "secondsSeeding": 90000,
              "secondsDownloading": 1800,
              "doneDate": 1733002000,
              "activityDate": 1733092000,
              "seedRatioLimit": 1.5,
              "seedRatioMode": 1,
              "seedIdleLimit": 45,
              "seedIdleMode": 2
            }
          ]
        }
      }
      """.utf8
    )

    let transport = MockRPCTransport { request, _ in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let args = body?["arguments"] as? [String: Any]
      let fields = args?["fields"] as? [String] ?? []
      let expected = [
        "secondsSeeding",
        "secondsDownloading",
        "doneDate",
        "activityDate",
        "seedRatioLimit",
        "seedRatioMode",
        "seedIdleLimit",
        "seedIdleMode",
      ]
      for field in expected {
        #expect(fields.contains(field))
      }
      return (torrentJSON, try Self.makeHTTPResponse(statusCode: 200))
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let torrents = try await client.getTorrents()
    let torrent = try #require(torrents.first)

    #expect(torrent.secondsSeeding == 90_000)
    #expect(torrent.secondsDownloading == 1_800)
    #expect(torrent.doneDate == 1_733_002_000)
    #expect(torrent.activityDate == 1_733_092_000)
    #expect(torrent.seedRatioLimit == 1.5)
    #expect(torrent.seedRatioMode == .single)
    #expect(torrent.seedIdleLimit == 45)
    #expect(torrent.seedIdleMode == .unlimited)
  }

  @Test("session-get decodes global ratio and idle seeding limits in classic and snake_case keys")
  func testSessionGetDecodesSeedingLimits() async throws {
    let payloads = [
      Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "seedRatioLimit": 2.5,
            "seedRatioLimited": true,
            "idle-seeding-limit": 60,
            "idle-seeding-limit-enabled": true
          }
        }
        """.utf8
      ),
      Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.1.0",
            "rpc-version": 18,
            "seed_ratio_limit": 1.25,
            "seed_ratio_limited": false,
            "idle_seeding_limit": 120,
            "idle_seeding_limit_enabled": true
          }
        }
        """.utf8
      ),
    ]

    let transport = MockRPCTransport { _, callIndex in
      (payloads[callIndex], try Self.makeHTTPResponse(statusCode: 200))
    }
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let classic = try await client.getSession()
    #expect(classic.seedRatioLimit == 2.5)
    #expect(classic.seedRatioLimited)
    #expect(classic.idleSeedingLimit == 60)
    #expect(classic.idleSeedingLimitEnabled)

    let snake = try await client.getSession()
    #expect(snake.seedRatioLimit == 1.25)
    #expect(!snake.seedRatioLimited)
    #expect(snake.idleSeedingLimit == 120)
    #expect(snake.idleSeedingLimitEnabled)
  }

  @Test("setTorrentSeedingLimits sends expected torrent-set payload and validates ids")
  func testSetTorrentSeedingLimitsPayload() async throws {
    let okJSON = Data(#"{"result":"success","arguments":{}}"#.utf8)
    let transport = MockRPCTransport { _, _ in
      (okJSON, try Self.makeHTTPResponse(statusCode: 200))
    }
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    try await client.setTorrentSeedingLimits(
      ids: [42],
      update: TorrentSeedingLimitsUpdate(
        seedRatioMode: .single,
        seedRatioLimit: 1.75,
        seedIdleMode: .unlimited,
        seedIdleLimit: nil
      )
    )

    let req = try #require(transport.requests.first)
    let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
    #expect(body?["method"] as? String == "torrent-set")
    let args = body?["arguments"] as? [String: Any]
    #expect(args?["ids"] as? [Int] == [42])
    #expect(args?["seedRatioMode"] as? Int == 1)
    #expect(args?["seedRatioLimit"] as? Double == 1.75)
    #expect(args?["seedIdleMode"] as? Int == 2)
    #expect(args?["seedIdleLimit"] == nil)

    await #expect(throws: TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")) {
      try await client.setTorrentSeedingLimits(
        ids: [],
        update: TorrentSeedingLimitsUpdate(seedRatioMode: .unlimited)
      )
    }
  }

  @Test("torrent-get requests labels and setTorrentLabels validates ids and comma rules")
  func testTorrentLabelsRPCReadWriteAndValidation() async throws {
    let torrentJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrents": [
            {
              "id": 21,
              "name": "Movie.4K.Remux",
              "status": 6,
              "percentDone": 1.0,
              "totalSize": 5000,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 0,
              "uploadRatio": 1.2,
              "uploadedEver": 6000,
              "downloadedEver": 5000,
              "eta": -1,
              "error": 0,
              "errorString": "",
              "downloadDir": "/Volumes/PT/Movies",
              "addedDate": 1733000000,
              "labels": [" Movies ", "Cross-Seed", "movies", ""]
            },
            {
              "id": 22,
              "name": "Legacy.Daemon.Torrent",
              "status": 6,
              "percentDone": 1.0,
              "totalSize": 1000,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 0,
              "uploadRatio": 1.0,
              "uploadedEver": 1000,
              "downloadedEver": 1000,
              "eta": -1,
              "error": 0,
              "errorString": "",
              "downloadDir": "/Volumes/PT/Movies",
              "addedDate": 1733000001
            }
          ]
        }
      }
      """.utf8
    )
    let okJSON = Data(#"{"result":"success","arguments":{}}"#.utf8)
    let addJSON = Data(
      """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 23,
            "name": "Added.With.Labels",
            "hashString": "abc123"
          }
        }
      }
      """.utf8
    )

    let transport = MockRPCTransport { request, _ in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let method = body?["method"] as? String ?? ""
      switch method {
      case "torrent-get":
        let args = body?["arguments"] as? [String: Any]
        let fields = args?["fields"] as? [String] ?? []
        #expect(fields.contains("labels"))
        return (torrentJSON, try Self.makeHTTPResponse(statusCode: 200))
      case "torrent-add":
        return (addJSON, try Self.makeHTTPResponse(statusCode: 200))
      default:
        return (okJSON, try Self.makeHTTPResponse(statusCode: 200))
      }
    }

    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let torrents = try await client.getTorrents()
    #expect(torrents.count == 2)
    #expect(torrents[0].labels == ["Movies", "Cross-Seed"])
    #expect(torrents[1].labels.isEmpty)

    try await client.setTorrentLabels(ids: [21, 22], labels: [" Movies ", "4K", "movies"])
    try await client.setTorrentLabels(ids: [21], labels: [])
    _ = try await client.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:abc123",
      downloadDir: "/Volumes/PT/Movies",
      paused: false,
      labels: ["Movies", "4K"]
    )
    _ = try await client.addTorrent(
      filenameOrMagnet: "magnet:?xt=urn:btih:def456",
      downloadDir: nil,
      paused: true,
      labels: []
    )

    let requests = transport.requests
    #expect(requests.count == 5)

    let setBody =
      try JSONSerialization.jsonObject(with: requests[1].httpBody ?? Data()) as? [String: Any]
    #expect(setBody?["method"] as? String == "torrent-set")
    let setArgs = setBody?["arguments"] as? [String: Any]
    #expect(setArgs?["ids"] as? [Int] == [21, 22])
    #expect(setArgs?["labels"] as? [String] == ["Movies", "4K"])

    let clearBody =
      try JSONSerialization.jsonObject(with: requests[2].httpBody ?? Data()) as? [String: Any]
    let clearArgs = clearBody?["arguments"] as? [String: Any]
    #expect(clearArgs?["ids"] as? [Int] == [21])
    #expect(clearArgs?["labels"] as? [String] == [])

    let addWithLabelsBody =
      try JSONSerialization.jsonObject(with: requests[3].httpBody ?? Data()) as? [String: Any]
    let addWithLabelsArgs = addWithLabelsBody?["arguments"] as? [String: Any]
    #expect(addWithLabelsArgs?["labels"] as? [String] == ["Movies", "4K"])

    let addNoLabelsBody =
      try JSONSerialization.jsonObject(with: requests[4].httpBody ?? Data()) as? [String: Any]
    let addNoLabelsArgs = addNoLabelsBody?["arguments"] as? [String: Any]
    #expect(addNoLabelsArgs?["labels"] == nil)

    await #expect(throws: TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")) {
      try await client.setTorrentLabels(ids: [], labels: ["Movies"])
    }
    await #expect(throws: TransmissionRPCError.invalidArgument("Labels cannot contain commas.")) {
      try await client.setTorrentLabels(ids: [21], labels: ["Movies,TV"])
    }
    await #expect(throws: TransmissionRPCError.invalidArgument("Label cannot be empty.")) {
      try await client.setTorrentLabels(ids: [21], labels: ["   "])
    }

    #expect(!SessionConfig(rpcVersion: 15).supportsLabels)
    #expect(SessionConfig(rpcVersion: 16).supportsLabels)
    #expect(SessionConfig(rpcVersion: 17).supportsLabels)
    #expect(SessionConfig(rpcVersion: 0).supportsLabels)
  }
}
