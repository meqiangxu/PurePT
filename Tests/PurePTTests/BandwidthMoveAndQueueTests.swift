import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class BandwidthMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var sessionFields: [String: Any]
  private var torrentsArrayJSON: [[String: Any]]
  private var torrentsPayloadJSON: Data
  private var lastKnownTorrentIDs: Set<Int>
  private var failMethods: Set<String> = []

  init(
    sessionFields: [String: Any]? = nil,
    torrentsJSON: String = "[]"
  ) {
    self.sessionFields =
      sessionFields ?? [
        "version": "4.0.6",
        "rpc-version": 17,
        "download-dir": "/Volumes/PT/FastNVMe",
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
        "peer-port": 51413,
        "speed-limit-down-enabled": false,
        "speed-limit-down": 5000,
        "speed-limit-up-enabled": true,
        "speed-limit-up": 2000,
        "alt-speed-enabled": false,
        "alt-speed-down": 500,
        "alt-speed-up": 250,
        "alt-speed-time-enabled": false,
        "alt-speed-time-begin": 540,
        "alt-speed-time-end": 1020,
        "alt-speed-time-day": 62,
      ]
    let parsed = Self.parseTorrentsArray(torrentsJSON)
    self.torrentsArrayJSON = parsed
    self.lastKnownTorrentIDs = Set(parsed.compactMap { $0["id"] as? Int })
    self.torrentsPayloadJSON = Data(
      #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
    )
  }

  private static func parseTorrentsArray(_ json: String) -> [[String: Any]] {
    let data = Data(json.utf8)
    return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock { recordedCalls.removeAll() }
  }

  func setFailMethods(_ methods: Set<String>) {
    lock.withLock { failMethods = methods }
  }

  func setTorrentsJSON(_ torrentsJSON: String) {
    lock.withLock {
      torrentsArrayJSON = Self.parseTorrentsArray(torrentsJSON)
      torrentsPayloadJSON = Data(
        #"{"result":"success","arguments":{"torrents":\#(torrentsJSON)}}"#.utf8
      )
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let (shouldFail, torrentsData, currentArray, removedIDs, currentSession):
      (
        Bool, Data, [[String: Any]], [Int], [String: Any]
      ) = lock.withLock {
        recordedCalls.append((method: method, arguments: arguments))
        let failed = failMethods.contains(method)
        if method == "session-set", !failed {
          for (key, value) in arguments {
            sessionFields[key] = value
          }
        }
        let currentIDs = Set(torrentsArrayJSON.compactMap { $0["id"] as? Int })
        var removed: [Int] = []
        if method == "torrent-get", !failed {
          if let idsString = arguments["ids"] as? String, idsString == "recently-active" {
            removed = Array(lastKnownTorrentIDs.subtracting(currentIDs)).sorted()
          }
          lastKnownTorrentIDs = currentIDs
        }
        return (failed, torrentsPayloadJSON, torrentsArrayJSON, removed, sessionFields)
      }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    if shouldFail {
      let json = Data(#"{"result":"simulated failure for \#(method)","arguments":{}}"#.utf8)
      return (json, okResponse)
    }

    switch method {
    case "session-get":
      let payload: [String: Any] = ["result": "success", "arguments": currentSession]
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, okResponse)
    case "torrent-get":
      if !removedIDs.isEmpty,
        let payload = try? JSONSerialization.data(withJSONObject: [
          "result": "success",
          "arguments": [
            "torrents": currentArray,
            "removed": removedIDs,
          ],
        ])
      {
        return (payload, okResponse)
      }
      return (torrentsData, okResponse)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 2,
            "downloadSpeed": 1000,
            "pausedTorrentCount": 0,
            "torrentCount": 3,
            "uploadSpeed": 2000,
            "cumulative-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 3,
              "sessionCount": 1,
              "secondsActive": 100
            },
            "current-stats": {
              "uploadedBytes": 0,
              "downloadedBytes": 0,
              "filesAdded": 3,
              "sessionCount": 1,
              "secondsActive": 100
            }
          }
        }
        """.utf8
      )
      return (json, okResponse)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Bandwidth, Turtle Mode, Move Data & Queue Tests")
struct BandwidthMoveAndQueueTests {
  private static let sampleTorrentsJSON = """
    [
      {
        "id": 1,
        "name": "Movie.4K.Remux",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 50000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 500000,
        "uploadRatio": 1.5,
        "uploadedEver": 75000000000,
        "downloadedEver": 50000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/FastNVMe",
        "addedDate": 1733000100,
        "downloadLimit": 2000,
        "downloadLimited": true,
        "uploadLimit": 500,
        "uploadLimited": true,
        "honorsSessionLimits": false,
        "bandwidthPriority": 1,
        "queuePosition": 2
      },
      {
        "id": 2,
        "name": "Show.S01.1080p",
        "status": 4,
        "percentDone": 0.4,
        "totalSize": 10000000000,
        "leftUntilDone": 6000000000,
        "rateDownload": 1200000,
        "rateUpload": 100000,
        "uploadRatio": 0.1,
        "uploadedEver": 1000000000,
        "downloadedEver": 4000000000,
        "eta": 5000,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/FastNVMe",
        "addedDate": 1733000200,
        "downloadLimit": 0,
        "downloadLimited": false,
        "uploadLimit": 0,
        "uploadLimited": false,
        "honorsSessionLimits": true,
        "bandwidthPriority": 0,
        "queuePosition": 0
      },
      {
        "id": 3,
        "name": "Archive.FLAC.Pack",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 2000000000,
        "leftUntilDone": 0,
        "rateDownload": 0,
        "rateUpload": 50000,
        "uploadRatio": 3.0,
        "uploadedEver": 6000000000,
        "downloadedEver": 2000000000,
        "eta": -1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/Volumes/PT/ArchiveHDD",
        "addedDate": 1733000300,
        "downloadLimit": 0,
        "downloadLimited": false,
        "uploadLimit": 300,
        "uploadLimited": true,
        "honorsSessionLimits": true,
        "bandwidthPriority": -1,
        "queuePosition": 1
      }
    ]
    """

  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "bandwidth")
  }

  // MARK: - Model & Formatter Tests

  @Test("SessionConfig decodes classic and snake_case alt-speed fields and computes effective caps")
  func testSessionConfigAltSpeedDecodingAndEffectiveCaps() throws {
    let classicData = Data(
      """
      {
        "version": "4.0.6",
        "rpc-version": 17,
        "speed-limit-down-enabled": true,
        "speed-limit-down": 10000,
        "speed-limit-up-enabled": false,
        "speed-limit-up": 2500,
        "alt-speed-enabled": false,
        "alt-speed-down": 500,
        "alt-speed-up": 150,
        "alt-speed-time-enabled": true,
        "alt-speed-time-begin": 540,
        "alt-speed-time-end": 1050,
        "alt-speed-time-day": 62
      }
      """.utf8
    )
    let classic = try JSONDecoder().decode(SessionConfig.self, from: classicData)
    #expect(classic.speedLimitDownEnabled)
    #expect(classic.speedLimitDown == 10_000)
    #expect(!classic.speedLimitUpEnabled)
    #expect(classic.speedLimitUp == 2_500)
    #expect(!classic.altSpeedEnabled)
    #expect(classic.altSpeedDown == 500)
    #expect(classic.altSpeedUp == 150)
    #expect(classic.altSpeedTimeEnabled)
    #expect(classic.altSpeedTimeBegin == 540)
    #expect(classic.altSpeedTimeEnd == 1050)
    #expect(classic.altSpeedTimeDay == 62)
    #expect(classic.altSpeedScheduleDays == .weekdays)
    #expect(classic.effectiveDownloadCapKBps == 10_000)
    #expect(classic.effectiveUploadCapKBps == nil)

    let snakeData = Data(
      """
      {
        "version": "4.1.0",
        "rpc-version": 18,
        "speed_limit_down_enabled": false,
        "speed_limit_down": -20,
        "speed_limit_up_enabled": true,
        "speed_limit_up": 4000,
        "alt_speed_enabled": true,
        "alt_speed_down": 300,
        "alt_speed_up": 120,
        "alt_speed_time_enabled": true,
        "alt_speed_time_begin": 2000,
        "alt_speed_time_end": -10,
        "alt_speed_time_day": 255
      }
      """.utf8
    )
    let snake = try JSONDecoder().decode(SessionConfig.self, from: snakeData)
    #expect(snake.speedLimitDown == 0)
    #expect(snake.speedLimitUpEnabled)
    #expect(snake.speedLimitUp == 4_000)
    #expect(snake.altSpeedEnabled)
    #expect(snake.altSpeedDown == 300)
    #expect(snake.altSpeedUp == 120)
    #expect(snake.altSpeedTimeBegin == 1_439)
    #expect(snake.altSpeedTimeEnd == 0)
    #expect(snake.altSpeedTimeDay == 127)
    #expect(snake.altSpeedScheduleDays == .everyDay)
    #expect(snake.effectiveDownloadCapKBps == 300)
    #expect(snake.effectiveUploadCapKBps == 120)
  }

  @Test("AltSpeedScheduleDays and speed/time formatters handle presets and boundaries")
  func testScheduleDaysAndFormatters() {
    #expect(AltSpeedScheduleDays.everyDay.rawValue == 127)
    #expect(AltSpeedScheduleDays.everyDay.summaryLabel == "Every day")
    #expect(AltSpeedScheduleDays.weekdays.rawValue == 62)
    #expect(AltSpeedScheduleDays.weekdays.summaryLabel == "Weekdays")
    #expect(AltSpeedScheduleDays.weekends.rawValue == 65)
    #expect(AltSpeedScheduleDays.weekends.summaryLabel == "Weekends")
    #expect(AltSpeedScheduleDays([.monday, .wednesday, .friday]).summaryLabel == "Mon, Wed, Fri")
    #expect(AltSpeedScheduleDays([]).summaryLabel == "No days")

    #expect(Formatters.speedLimitKBps(0) == "0 KB/s")
    #expect(Formatters.speedLimitKBps(-10) == "0 KB/s")
    #expect(Formatters.speedLimitKBps(500) == "500 KB/s")
    #expect(Formatters.speedLimitKBps(1_000) == "1000 KB/s")
    #expect(Formatters.speedLimitKBps(1_024) == "1 MB/s")
    #expect(Formatters.speedLimitKBps(2_560) == "2.5 MB/s")

    #expect(Formatters.minutesOfDay(0) == "00:00")
    #expect(Formatters.minutesOfDay(540) == "09:00")
    #expect(Formatters.minutesOfDay(1_050) == "17:30")
    #expect(Formatters.minutesOfDay(1_439) == "23:59")
    #expect(Formatters.minutesOfDay(1_440) == "00:00")
  }

  @Test("Torrent decodes bandwidth/queue fields and preserves them in withPeers")
  func testTorrentBandwidthFieldsAndWithPeersPreservation() throws {
    let json = Data(
      """
      {
        "id": 42,
        "name": "Test.Torrent",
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
        "addedDate": 1000,
        "downloadLimit": 1500,
        "downloadLimited": true,
        "uploadLimit": 250,
        "uploadLimited": true,
        "honorsSessionLimits": false,
        "bandwidthPriority": 1,
        "queuePosition": 7
      }
      """.utf8
    )

    let torrent = try JSONDecoder().decode(Torrent.self, from: json)
    #expect(torrent.downloadLimit == 1_500)
    #expect(torrent.downloadLimited)
    #expect(torrent.uploadLimit == 250)
    #expect(torrent.uploadLimited)
    #expect(!torrent.honorsSessionLimits)
    #expect(torrent.bandwidthPriority == .high)
    #expect(torrent.queuePosition == 7)
    #expect(torrent.hasCustomSpeedLimit)

    let peer = TorrentPeer(
      address: "10.0.0.1", port: 51413, clientName: "Transmission",
      progress: 1.0, rateToClient: 0, rateToPeer: 1024
    )
    let withPeer = torrent.withPeers([peer])
    #expect(withPeer.peers.count == 1)
    #expect(withPeer.downloadLimit == 1_500)
    #expect(withPeer.downloadLimited)
    #expect(withPeer.uploadLimit == 250)
    #expect(withPeer.uploadLimited)
    #expect(!withPeer.honorsSessionLimits)
    #expect(withPeer.bandwidthPriority == .high)
    #expect(withPeer.queuePosition == 7)

    // Unknown bandwidthPriority rawValue gracefully defaults to .normal
    let unknownPriJSON = Data(
      """
      {"id": 43, "bandwidthPriority": 99}
      """.utf8
    )
    let fallback = try JSONDecoder().decode(Torrent.self, from: unknownPriJSON)
    #expect(fallback.bandwidthPriority == .normal)
    #expect(fallback.honorsSessionLimits)
  }

  // MARK: - TransmissionRPCClient Tests

  @Test("torrent-get requests bandwidth and queue fields and decodes them")
  func testTorrentGetRequestsBandwidthAndQueueFields() async throws {
    let transport = BandwidthMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let torrents = try await client.getTorrents()
    #expect(torrents.count == 3)
    #expect(torrents[0].bandwidthPriority == .high)
    #expect(torrents[0].queuePosition == 2)
    #expect(torrents[0].downloadLimited)
    #expect(torrents[0].downloadLimit == 2_000)
    #expect(!torrents[0].honorsSessionLimits)

    let call = try #require(transport.calls.first(where: { $0.method == "torrent-get" }))
    let fields = call.arguments["fields"] as? [String] ?? []
    for required in [
      "downloadLimit",
      "downloadLimited",
      "uploadLimit",
      "uploadLimited",
      "honorsSessionLimits",
      "bandwidthPriority",
      "queuePosition",
    ] {
      #expect(fields.contains(required))
    }
  }

  @Test("setSession encodes global bandwidth/schedule fields and validates bounds")
  func testSetSessionBandwidthValidationAndPayload() async throws {
    let transport = BandwidthMockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let update = SessionUpdate(
      speedLimitDownEnabled: true,
      speedLimitDown: 8_000,
      speedLimitUpEnabled: true,
      speedLimitUp: 3_000,
      altSpeedEnabled: true,
      altSpeedDown: 400,
      altSpeedUp: 100,
      altSpeedTimeEnabled: true,
      altSpeedTimeBegin: 1_320,
      altSpeedTimeEnd: 420,
      altSpeedTimeDay: AltSpeedScheduleDays.weekdays.rawValue
    )
    try await client.setSession(update)

    let call = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(call.arguments["speed-limit-down-enabled"] as? Bool == true)
    #expect(call.arguments["speed-limit-down"] as? Int == 8_000)
    #expect(call.arguments["speed-limit-up-enabled"] as? Bool == true)
    #expect(call.arguments["speed-limit-up"] as? Int == 3_000)
    #expect(call.arguments["alt-speed-enabled"] as? Bool == true)
    #expect(call.arguments["alt-speed-down"] as? Int == 400)
    #expect(call.arguments["alt-speed-up"] as? Int == 100)
    #expect(call.arguments["alt-speed-time-enabled"] as? Bool == true)
    #expect(call.arguments["alt-speed-time-begin"] as? Int == 1_320)
    #expect(call.arguments["alt-speed-time-end"] as? Int == 420)
    #expect(call.arguments["alt-speed-time-day"] as? Int == 62)
    // PT Safe Mode fields omitted when not explicitly updated
    #expect(call.arguments["dht-enabled"] == nil)
    #expect(call.arguments["pex-enabled"] == nil)
    #expect(call.arguments["lpd-enabled"] == nil)

    await #expect(
      throws: TransmissionRPCError.invalidArgument("Download speed limit cannot be negative.")
    ) {
      try await client.setSession(SessionUpdate(speedLimitDown: -1))
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument(
        "Alt-speed start time must be between 0 and 1439 minutes.")
    ) {
      try await client.setSession(SessionUpdate(altSpeedTimeBegin: 1_440))
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument(
        "Alt-speed schedule day bitmask must be between 0 and 127.")
    ) {
      try await client.setSession(SessionUpdate(altSpeedTimeDay: 128))
    }
  }

  @Test("setLocation sends torrent-set-location with move true/false and validates arguments")
  func testSetLocationPayloadAndValidation() async throws {
    let transport = BandwidthMockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let id3 = TorrentID.fallback(transmissionID: 3)

    try await client.setLocation(ids: [id1, id2], location: "  /Volumes/NAS/Archive  ", move: true)
    try await client.setLocation(ids: [id3], location: "/Volumes/NAS/CrossSeed", move: false)

    let calls = transport.calls.filter { $0.method == "torrent-set-location" }
    #expect(calls.count == 2)
    #expect(calls[0].arguments["ids"] as? [Int] == [1, 2])
    #expect(calls[0].arguments["location"] as? String == "/Volumes/NAS/Archive")
    #expect(calls[0].arguments["move"] as? Bool == true)

    #expect(calls[1].arguments["ids"] as? [Int] == [3])
    #expect(calls[1].arguments["location"] as? String == "/Volumes/NAS/CrossSeed")
    #expect(calls[1].arguments["move"] as? Bool == false)

    await #expect(throws: TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")) {
      try await client.setLocation(ids: [], location: "/Volumes/NAS", move: true)
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument("Destination path cannot be empty.")
    ) {
      try await client.setLocation(ids: [id1], location: "   ", move: true)
    }
  }

  @Test("setTorrentBandwidth and moveTorrentQueue send expected RPC payloads and validate inputs")
  func testSetTorrentBandwidthAndQueuePayloads() async throws {
    let transport = BandwidthMockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let id3 = TorrentID.fallback(transmissionID: 3)

    try await client.setTorrentBandwidth(
      ids: [id1, id3],
      update: TorrentBandwidthUpdate(
        downloadLimited: true,
        downloadLimit: 2_500,
        uploadLimited: true,
        uploadLimit: 750,
        honorsSessionLimits: false,
        bandwidthPriority: .high
      )
    )

    let setCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(setCall.arguments["ids"] as? [Int] == [1, 3])
    #expect(setCall.arguments["downloadLimited"] as? Bool == true)
    #expect(setCall.arguments["downloadLimit"] as? Int == 2_500)
    #expect(setCall.arguments["uploadLimited"] as? Bool == true)
    #expect(setCall.arguments["uploadLimit"] as? Int == 750)
    #expect(setCall.arguments["honorsSessionLimits"] as? Bool == false)
    #expect(setCall.arguments["bandwidthPriority"] as? Int == 1)

    // Empty update is a clean no-op
    transport.resetCalls()
    try await client.setTorrentBandwidth(ids: [id1], update: TorrentBandwidthUpdate())
    #expect(transport.calls.isEmpty)

    // Validation failures
    await #expect(throws: TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")) {
      try await client.setTorrentBandwidth(
        ids: [], update: TorrentBandwidthUpdate(bandwidthPriority: .low))
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument("Download limit cannot be negative.")
    ) {
      try await client.setTorrentBandwidth(
        ids: [id1], update: TorrentBandwidthUpdate(downloadLimit: -5))
    }
    await #expect(throws: TransmissionRPCError.invalidArgument("Upload limit cannot be negative."))
    {
      try await client.setTorrentBandwidth(
        ids: [id1], update: TorrentBandwidthUpdate(uploadLimit: -1))
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument(
        "Enabled download limit must be at least 1 KB/s.")
    ) {
      try await client.setTorrentBandwidth(
        ids: [id1], update: TorrentBandwidthUpdate(downloadLimited: true, downloadLimit: 0))
    }
    await #expect(
      throws: TransmissionRPCError.invalidArgument("Enabled upload limit must be at least 1 KB/s.")
    ) {
      try await client.setTorrentBandwidth(
        ids: [id1], update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 0))
    }

    // Partial updates enabling speed caps without overwriting existing numeric limits succeed
    transport.resetCalls()
    try await client.setTorrentBandwidth(
      ids: [id1],
      update: TorrentBandwidthUpdate(downloadLimited: true)
    )
    let partialDownloadCall = try #require(
      transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(partialDownloadCall.arguments["downloadLimited"] as? Bool == true)
    #expect(partialDownloadCall.arguments["downloadLimit"] == nil)

    transport.resetCalls()
    try await client.setTorrentBandwidth(
      ids: [id1],
      update: TorrentBandwidthUpdate(uploadLimited: true)
    )
    let partialUploadCall = try #require(
      transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(partialUploadCall.arguments["uploadLimited"] as? Bool == true)
    #expect(partialUploadCall.arguments["uploadLimit"] == nil)

    // Disabling a per-torrent speed cap succeeds without providing a numeric limit
    transport.resetCalls()
    try await client.setTorrentBandwidth(
      ids: [id1],
      update: TorrentBandwidthUpdate(downloadLimited: false, uploadLimited: false)
    )
    let disableCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(disableCall.arguments["downloadLimited"] as? Bool == false)
    #expect(disableCall.arguments["uploadLimited"] as? Bool == false)

    // Queue actions
    transport.resetCalls()
    for action in TorrentQueueAction.allCases {
      try await client.moveTorrentQueue(ids: [id2, id3], action: action)
    }
    #expect(
      transport.calls.map(\.method) == [
        "queue-move-top",
        "queue-move-up",
        "queue-move-down",
        "queue-move-bottom",
      ]
    )
    for call in transport.calls {
      #expect(call.arguments["ids"] as? [Int] == [2, 3])
    }

    await #expect(throws: TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")) {
      try await client.moveTorrentQueue(ids: [], action: .moveToTop)
    }
  }

  // MARK: - AppState ViewModel Tests

  @Test("AppState toggles Turtle Mode, preserves PT Safe Mode invariant, and handles errors")
  @MainActor
  func testAppStateTurtleModeAndGlobalBandwidth() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = BandwidthMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    #expect(!state.isTurtleModeEnabled)
    transport.resetCalls()

    // One-click Turtle Mode ON
    await state.toggleTurtleMode()
    #expect(state.isTurtleModeEnabled)
    #expect(state.actionNotice?.style == .success)
    #expect(state.actionNotice?.message.contains("Turtle Mode enabled") == true)

    let setCall = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(setCall.arguments["alt-speed-enabled"] as? Bool == true)
    #expect(setCall.arguments["dht-enabled"] == nil)

    // PT Safe Mode invariant: updateGlobalBandwidth strips any accidental dht/pex/lpd flags.
    transport.resetCalls()
    let saved = await state.updateGlobalBandwidth(
      SessionUpdate(
        dhtEnabled: true,
        pexEnabled: true,
        lpdEnabled: true,
        altSpeedDown: 300,
        altSpeedUp: 120,
        altSpeedTimeEnabled: true,
        altSpeedTimeBegin: 600,
        altSpeedTimeEnd: 1_080,
        altSpeedTimeDay: AltSpeedScheduleDays.everyDay.rawValue
      )
    )
    #expect(saved)
    let sanitizedCall = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(sanitizedCall.arguments["dht-enabled"] == nil)
    #expect(sanitizedCall.arguments["pex-enabled"] == nil)
    #expect(sanitizedCall.arguments["lpd-enabled"] == nil)
    #expect(state.sessionConfig?.isPTSafe == true)
    #expect(state.sessionConfig?.altSpeedDown == 300)
    #expect(state.sessionConfig?.altSpeedUp == 120)
    #expect(state.sessionConfig?.altSpeedTimeEnabled == true)
    #expect(state.sessionConfig?.altSpeedTimeBegin == 600)
    #expect(state.sessionConfig?.altSpeedTimeEnd == 1_080)
    #expect(state.sessionConfig?.altSpeedTimeDay == 127)

    // Failure path emits error notice and returns false
    transport.setFailMethods(["session-set"])
    let failed = await state.updateGlobalBandwidth(SessionUpdate(altSpeedEnabled: false))
    #expect(!failed)
    #expect(state.actionNotice?.style == .error)
    #expect(!state.isUpdatingGlobalBandwidth)
  }

  @Test("AppState Move Data manages sheet lifecycle, batch moves, cross-seed relink, and errors")
  @MainActor
  func testAppStateMoveDataLifecycleAndExecution() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = BandwidthMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let t1 = try #require(state.torrents.first(where: { $0.id == id1 }))
    let t2 = try #require(state.torrents.first(where: { $0.id == id2 }))

    state.openMoveDataSheet(for: [t1, t2])
    #expect(state.isMoveDataSheetPresented)
    #expect(state.isAnyModalSheetPresented)
    #expect(state.moveDataTargetTorrents.map(\.id).sorted() == [id1, id2])

    transport.resetCalls()
    try await state.moveTorrents([t1, t2], to: "/Volumes/HDD/Seeding", move: true)
    let moveCall = try #require(
      transport.calls.first(where: { $0.method == "torrent-set-location" })
    )
    #expect(moveCall.arguments["ids"] as? [Int] == [1, 2])
    #expect(moveCall.arguments["location"] as? String == "/Volumes/HDD/Seeding")
    #expect(moveCall.arguments["move"] as? Bool == true)
    #expect(state.actionNotice?.style == .success)
    #expect(state.actionNotice?.message.contains("Moved 2 torrents") == true)

    // Cross-seed relink (move: false)
    transport.resetCalls()
    try await state.moveTorrents([t1], to: "/Volumes/HDD/Existing", move: false)
    let relinkCall = try #require(
      transport.calls.first(where: { $0.method == "torrent-set-location" })
    )
    #expect(relinkCall.arguments["move"] as? Bool == false)
    #expect(state.actionNotice?.message.contains("Updated location for") == true)

    // Error propagates to MoveDataSheet so it stays open and displays inline error
    transport.setFailMethods(["torrent-set-location"])
    do {
      try await state.moveTorrents([t1], to: "/Volumes/Missing", move: true)
      Issue.record("Expected moveTorrents to throw on RPC failure")
    } catch {
      #expect(error.localizedDescription.contains("simulated failure"))
    }
    transport.setFailMethods([])

    // Removing target torrents on refresh automatically dismisses the Move Data sheet
    transport.setTorrentsJSON("[]")
    await state.refresh(forceSessionFetch: false)
    #expect(!state.isMoveDataSheetPresented)
    #expect(state.moveDataTargetIDs.isEmpty)
  }

  @Test("AppState per-torrent priority, bandwidth overrides, queue controls, and Queue Order sort")
  @MainActor
  func testAppStatePerTorrentBandwidthQueueAndSort() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = BandwidthMockTransport(torrentsJSON: Self.sampleTorrentsJSON)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)

    // Queue Order sort orders by queuePosition ascending: id 2 (#0), id 3 (#1), id 1 (#2)
    let id1 = TorrentID.fallback(transmissionID: 1)
    let id2 = TorrentID.fallback(transmissionID: 2)
    let id3 = TorrentID.fallback(transmissionID: 3)
    state.sortOption = .queuePosition
    state.sortAscending = TorrentSortOption.queuePosition.defaultAscending
    #expect(state.sortAscending)
    #expect(state.filteredTorrents.map(\.id) == [id2, id3, id1])

    let t1 = try #require(state.torrents.first(where: { $0.id == id1 }))  // high
    let t2 = try #require(state.torrents.first(where: { $0.id == id2 }))  // normal
    let t3 = try #require(state.torrents.first(where: { $0.id == id3 }))  // low

    // Priority membership checks for context menus and batch inspector
    #expect(state.priorityMembership(.high, in: [t1]) == .all)
    #expect(state.priorityMembership(.high, in: [t1, t2]) == .partial)
    #expect(state.priorityMembership(.low, in: [t1, t2]) == .none)

    // Batch priority update
    transport.resetCalls()
    await state.setBandwidthPriority(.high, for: [t2, t3])
    let priCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(priCall.arguments["ids"] as? [Int] == [2, 3])
    #expect(priCall.arguments["bandwidthPriority"] as? Int == 1)
    #expect(state.actionNotice?.style == .success)

    // Per-torrent bandwidth override
    transport.resetCalls()
    await state.updateTorrentBandwidth(
      for: [t2],
      update: TorrentBandwidthUpdate(
        downloadLimited: true,
        downloadLimit: 1_500,
        honorsSessionLimits: false
      )
    )
    let bwCall = try #require(transport.calls.first(where: { $0.method == "torrent-set" }))
    #expect(bwCall.arguments["ids"] as? [Int] == [2])
    #expect(bwCall.arguments["downloadLimited"] as? Bool == true)
    #expect(bwCall.arguments["downloadLimit"] as? Int == 1_500)
    #expect(bwCall.arguments["honorsSessionLimits"] as? Bool == false)

    // Guard against enabling a 0 KB/s upload cap (prevents accidental H&R seed stall)
    transport.resetCalls()
    await state.updateTorrentBandwidth(
      for: [t2],
      update: TorrentBandwidthUpdate(uploadLimited: true, uploadLimit: 0)
    )
    #expect(transport.calls.filter { $0.method == "torrent-set" }.isEmpty)
    #expect(state.actionNotice?.style == .error)
    #expect(state.actionNotice?.message.contains("at least 1 KB/s") == true)

    // Queue movement actions
    transport.resetCalls()
    await state.moveTorrentsInQueue([t1, t3], action: .moveToTop)
    let queueCall = try #require(transport.calls.first(where: { $0.method == "queue-move-top" }))
    #expect(queueCall.arguments["ids"] as? [Int] == [1, 3])
    #expect(state.actionNotice?.style == .info)
    #expect(state.actionNotice?.message.contains("2 torrents to top of queue") == true)
  }

  @Test("Stale in-flight refresh session-get cannot overwrite newer Turtle Mode mutation")
  @MainActor
  func testStaleRefreshSessionGetDoesNotOverwriteTurtleMutation() async throws {
    final class RacingSessionTransport: RPCTransport, @unchecked Sendable {
      private let lock = NSLock()
      private var sessionGetCount = 0
      private var altSpeedEnabled = false
      private var holdContinuation: CheckedContinuation<Void, Never>?
      private var blockedContinuation: CheckedContinuation<Void, Never>?

      func waitUntilStaleSessionGetBlocked() async {
        await withCheckedContinuation { cont in
          lock.withLock {
            if holdContinuation != nil {
              cont.resume()
            } else {
              blockedContinuation = cont
            }
          }
        }
      }

      func releaseStaleSessionGet() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
          let c = holdContinuation
          holdContinuation = nil
          return c
        }
        cont?.resume()
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let bodyObj =
          try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        let method = bodyObj?["method"] as? String ?? ""
        let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

        guard let url = request.url,
          let okResponse = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else {
          throw URLError(.badServerResponse)
        }

        if method == "session-set" {
          lock.withLock {
            if let enabled = arguments["alt-speed-enabled"] as? Bool {
              altSpeedEnabled = enabled
            }
          }
          return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
        }

        if method == "session-get" {
          let (callNumber, snapshotAltSpeed): (Int, Bool) = lock.withLock {
            sessionGetCount += 1
            return (sessionGetCount, altSpeedEnabled)
          }
          if callNumber == 2 {
            // Pause second session-get so toggleTurtleMode runs while refresh is in flight.
            await withCheckedContinuation { cont in
              let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                holdContinuation = cont
                let w = blockedContinuation
                blockedContinuation = nil
                return w
              }
              waiter?.resume()
            }
          }
          let payload: [String: Any] = [
            "result": "success",
            "arguments": [
              "version": "4.0.6",
              "rpc-version": 17,
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
              "alt-speed-enabled": snapshotAltSpeed,
              "alt-speed-down": 500,
              "alt-speed-up": 250,
            ],
          ]
          let data = try JSONSerialization.data(withJSONObject: payload)
          return (data, okResponse)
        }

        if method == "torrent-get" {
          return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), okResponse)
        }

        let statsJSON = Data(
          """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": 0,
              "downloadSpeed": 0,
              "pausedTorrentCount": 0,
              "torrentCount": 0,
              "uploadSpeed": 0,
              "cumulative-stats": {
                "uploadedBytes": 0, "downloadedBytes": 0,
                "filesAdded": 0, "sessionCount": 1, "secondsActive": 0
              },
              "current-stats": {
                "uploadedBytes": 0, "downloadedBytes": 0,
                "filesAdded": 0, "sessionCount": 1, "secondsActive": 0
              }
            }
          }
          """.utf8
        )
        return (statsJSON, okResponse)
      }
    }

    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let transport = RacingSessionTransport()
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // Initial connect: altSpeedEnabled == false
    await state.refresh(forceSessionFetch: true)
    #expect(!state.isTurtleModeEnabled)

    // Start a periodic refresh that fetches stale altSpeedEnabled == false
    let refreshTask = Task { await state.refresh(forceSessionFetch: true) }
    await transport.waitUntilStaleSessionGetBlocked()

    // Toggle Turtle Mode ON while refresh's session-get is still in flight
    await state.toggleTurtleMode()
    #expect(state.isTurtleModeEnabled)

    // Release stale refresh session-get and verify it does NOT clobber Turtle Mode back to false
    transport.releaseStaleSessionGet()
    await refreshTask.value
    #expect(state.isTurtleModeEnabled)
  }
}
