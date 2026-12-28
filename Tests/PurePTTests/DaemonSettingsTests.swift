import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class DaemonSettingsMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedCalls: [(method: String, arguments: [String: Any])] = []
  private var sessionFields: [String: Any]
  private var failMethodErrors: [String: String] = [:]
  private var forceUnsafeAfterSet: Bool = false
  private var holdSessionSetContinuation: CheckedContinuation<Void, Never>?
  private var sessionSetArrivedContinuation: CheckedContinuation<Void, Never>?
  private var shouldHoldNextSessionSet: Bool = false

  init(sessionFields: [String: Any]? = nil) {
    self.sessionFields =
      sessionFields ?? [
        "version": "4.0.6",
        "rpc-version": 17,
        "download-dir": "/Volumes/PT/Downloads",
        "incomplete-dir-enabled": false,
        "incomplete-dir": "/Volumes/PT/Incomplete",
        "rename-partial-files": true,
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
        "peer-port": 51413,
        "peer-port-random-on-start": false,
        "port-forwarding-enabled": false,
        "utp-enabled": true,
        "encryption": "preferred",
        "peer-limit-global": 200,
        "peer-limit-per-torrent": 50,
        "download-queue-enabled": true,
        "download-queue-size": 5,
        "seed-queue-enabled": false,
        "seed-queue-size": 10,
        "cache-size-mb": 4,
      ]
  }

  var calls: [(method: String, arguments: [String: Any])] {
    lock.withLock { recordedCalls }
  }

  func resetCalls() {
    lock.withLock { recordedCalls.removeAll() }
  }

  func setFailMethod(_ method: String, result: String?) {
    lock.withLock {
      failMethodErrors[method] = result
    }
  }

  func setForceUnsafeAfterSet(_ value: Bool) {
    lock.withLock {
      forceUnsafeAfterSet = value
    }
  }

  func holdNextSessionSet() {
    lock.withLock {
      shouldHoldNextSessionSet = true
    }
  }

  func waitUntilSessionSetHeld() async {
    await withCheckedContinuation { cont in
      lock.withLock {
        if holdSessionSetContinuation != nil {
          cont.resume()
        } else {
          sessionSetArrivedContinuation = cont
        }
      }
    }
  }

  func releaseHeldSessionSet() {
    let cont: CheckedContinuation<Void, Never>? = lock.withLock {
      let c = holdSessionSetContinuation
      holdSessionSetContinuation = nil
      return c
    }
    cont?.resume()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let (failMessage, shouldHold): (String?, Bool) = lock.withLock {
      recordedCalls.append((method: method, arguments: arguments))
      let hold = method == "session-set" && shouldHoldNextSessionSet
      if hold {
        shouldHoldNextSessionSet = false
      }
      return (failMethodErrors[method], hold)
    }

    if shouldHold {
      await withCheckedContinuation { cont in
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
          holdSessionSetContinuation = cont
          let arrived = sessionSetArrivedContinuation
          sessionSetArrivedContinuation = nil
          return arrived
        }
        waiter?.resume()
      }
    }

    guard let url = request.url,
      let okResponse = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    else {
      throw URLError(.badServerResponse)
    }

    if let failMessage {
      let payload: [String: Any] = ["result": failMessage, "arguments": [:]]
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, okResponse)
    }

    switch method {
    case "session-set":
      lock.withLock {
        for (key, value) in arguments {
          sessionFields[key] = value
        }
        if forceUnsafeAfterSet && arguments["dht-enabled"] == nil {
          sessionFields["dht-enabled"] = true
        }
      }
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)

    case "session-get":
      let currentSession = lock.withLock { sessionFields }
      let payload: [String: Any] = ["result": "success", "arguments": currentSession]
      let data = try JSONSerialization.data(withJSONObject: payload)
      return (data, okResponse)

    case "port-test":
      return (Data(#"{"result":"success","arguments":{"port-is-open":true}}"#.utf8), okResponse)

    case "torrent-get":
      return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), okResponse)

    case "session-stats":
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

    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), okResponse)
    }
  }
}

@Suite("Daemon & Network Settings Tests")
struct DaemonSettingsTests {
  private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestUserDefaults.makeIsolated(scope: "daemonSettings")
  }

  @MainActor
  private static func waitUntil(
    timeoutNanoseconds: UInt64 = 2_000_000_000,
    condition: @MainActor () -> Bool
  ) async throws {
    let step: UInt64 = 10_000_000
    var elapsed: UInt64 = 0
    while !condition() {
      if elapsed >= timeoutNanoseconds {
        Issue.record("Timed out waiting for AppState condition")
        return
      }
      try await Task.sleep(nanoseconds: step)
      elapsed += step
    }
  }

  // MARK: - SessionConfig Decoding

  @Test("SessionConfig decodes kebab-case, snake_case, and kebab-over-snake precedence")
  func testSessionConfigDecodingVariants() throws {
    let kebabJSON = Data(
      """
      {
        "version": "4.0.6",
        "rpc-version": 17,
        "download-dir": "/Volumes/PT/Downloads",
        "incomplete-dir-enabled": true,
        "incomplete-dir": "/Volumes/PT/Incomplete",
        "rename-partial-files": false,
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
        "peer-port": 54321,
        "peer-port-random-on-start": true,
        "port-forwarding-enabled": true,
        "utp-enabled": false,
        "encryption": "required",
        "peer-limit-global": 500,
        "peer-limit-per-torrent": 80,
        "download-queue-enabled": false,
        "download-queue-size": 12,
        "seed-queue-enabled": true,
        "seed-queue-size": 40,
        "cache-size-mb": 64
      }
      """.utf8
    )
    let kebab = try JSONDecoder().decode(SessionConfig.self, from: kebabJSON)
    #expect(kebab.downloadDir == "/Volumes/PT/Downloads")
    #expect(kebab.incompleteDirEnabled)
    #expect(kebab.incompleteDir == "/Volumes/PT/Incomplete")
    #expect(!kebab.renamePartialFiles)
    #expect(kebab.isPTSafe)
    #expect(kebab.peerPort == 54_321)
    #expect(kebab.peerPortRandomOnStart)
    #expect(kebab.portForwardingEnabled)
    #expect(!kebab.utpEnabled)
    #expect(kebab.encryption == .required)
    #expect(kebab.peerLimitGlobal == 500)
    #expect(kebab.peerLimitPerTorrent == 80)
    #expect(!kebab.downloadQueueEnabled)
    #expect(kebab.downloadQueueSize == 12)
    #expect(kebab.seedQueueEnabled)
    #expect(kebab.seedQueueSize == 40)
    #expect(kebab.cacheSizeMB == 64)

    let snakeJSON = Data(
      """
      {
        "version": "4.1.0",
        "rpc_version": 18,
        "download_dir": "/srv/pt/done",
        "incomplete_dir_enabled": true,
        "incomplete_dir": "/srv/pt/tmp",
        "rename_partial_files": false,
        "dht_enabled": false,
        "pex_enabled": false,
        "lpd_enabled": false,
        "peer_port": 49152,
        "peer_port_random_on_start": true,
        "port_forwarding_enabled": true,
        "utp_enabled": false,
        "encryption": "tolerated",
        "peer_limit_global": 350,
        "peer_limit_per_torrent": 60,
        "download_queue_enabled": false,
        "download_queue_size": 8,
        "seed_queue_enabled": true,
        "seed_queue_size": 25,
        "cache_size_mb": 128
      }
      """.utf8
    )
    let snake = try JSONDecoder().decode(SessionConfig.self, from: snakeJSON)
    #expect(snake.rpcVersion == 18)
    #expect(snake.downloadDir == "/srv/pt/done")
    #expect(snake.incompleteDirEnabled)
    #expect(snake.incompleteDir == "/srv/pt/tmp")
    #expect(!snake.renamePartialFiles)
    #expect(snake.isPTSafe)
    #expect(snake.peerPort == 49_152)
    #expect(snake.peerPortRandomOnStart)
    #expect(snake.portForwardingEnabled)
    #expect(!snake.utpEnabled)
    #expect(snake.encryption == .tolerated)
    #expect(snake.peerLimitGlobal == 350)
    #expect(snake.peerLimitPerTorrent == 60)
    #expect(!snake.downloadQueueEnabled)
    #expect(snake.downloadQueueSize == 8)
    #expect(snake.seedQueueEnabled)
    #expect(snake.seedQueueSize == 25)
    #expect(snake.cacheSizeMB == 128)

    // Kebab-case takes precedence over snake_case when both are present.
    let mixedJSON = Data(
      """
      {
        "peer-port": 60001,
        "peer_port": 51413,
        "cache-size-mb": 32,
        "cache_size_mb": 4,
        "dht-enabled": false,
        "dht_enabled": true,
        "pex-enabled": false,
        "lpd-enabled": false
      }
      """.utf8
    )
    let mixed = try JSONDecoder().decode(SessionConfig.self, from: mixedJSON)
    #expect(mixed.peerPort == 60_001)
    #expect(mixed.cacheSizeMB == 32)
    #expect(mixed.isPTSafe)
  }

  @Test(
    "SessionConfig defaults fail closed for PT safety, fall back encryption, and clamp negatives")
  func testSessionConfigDefaultsEncryptionFallbackAndClamping() throws {
    let minimal = try JSONDecoder().decode(SessionConfig.self, from: Data("{}".utf8))
    // PT Safe Mode must fail closed when discovery keys are omitted.
    #expect(minimal.dhtEnabled)
    #expect(minimal.pexEnabled)
    #expect(minimal.lpdEnabled)
    #expect(!minimal.isPTSafe)

    #expect(minimal.peerPort == 51_413)
    #expect(!minimal.peerPortRandomOnStart)
    #expect(!minimal.portForwardingEnabled)
    #expect(minimal.utpEnabled)
    #expect(minimal.encryption == .preferred)
    #expect(minimal.peerLimitGlobal == 200)
    #expect(minimal.peerLimitPerTorrent == 50)
    #expect(minimal.downloadQueueEnabled)
    #expect(minimal.downloadQueueSize == 5)
    #expect(!minimal.seedQueueEnabled)
    #expect(minimal.seedQueueSize == 10)
    #expect(!minimal.incompleteDirEnabled)
    #expect(minimal.incompleteDir == "")
    #expect(minimal.renamePartialFiles)
    #expect(minimal.cacheSizeMB == 4)

    #expect(PeerEncryptionMode(rpcValue: "  REQUIRED \n") == .required)
    #expect(PeerEncryptionMode(rpcValue: "Tolerated") == .tolerated)
    #expect(PeerEncryptionMode(rpcValue: "unknown-mode") == .preferred)
    #expect(PeerEncryptionMode(rpcValue: nil) == .preferred)

    let negativeJSON = Data(
      """
      {
        "encryption": "  invalid ",
        "peer-limit-global": -10,
        "peer-limit-per-torrent": -5,
        "download-queue-size": -1,
        "seed-queue-size": -2,
        "cache-size-mb": -16
      }
      """.utf8
    )
    let clamped = try JSONDecoder().decode(SessionConfig.self, from: negativeJSON)
    #expect(clamped.encryption == .preferred)
    #expect(clamped.peerLimitGlobal == 0)
    #expect(clamped.peerLimitPerTorrent == 0)
    #expect(clamped.downloadQueueSize == 0)
    #expect(clamped.seedQueueSize == 0)
    #expect(clamped.cacheSizeMB == 0)
  }

  // MARK: - SessionUpdate Encoding & RPC Validation

  @Test("setSession encodes daemon fields, trims paths, omits nils, and validates bounds")
  func testSetSessionDaemonPayloadAndValidation() async throws {
    let transport = DaemonSettingsMockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)

    let update = SessionUpdate(
      downloadDir: "  /Volumes/PT/Complete  ",
      peerPort: 65_535,
      peerPortRandomOnStart: false,
      portForwardingEnabled: true,
      utpEnabled: false,
      encryption: .required,
      peerLimitGlobal: 65_535,
      peerLimitPerTorrent: 1,
      downloadQueueEnabled: false,
      downloadQueueSize: 0,
      seedQueueEnabled: true,
      seedQueueSize: 10_000,
      incompleteDirEnabled: true,
      incompleteDir: "  /Volumes/PT/Incomplete  ",
      renamePartialFiles: false,
      cacheSizeMB: 0
    )
    try await client.setSession(update)

    let call = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(call.arguments["download-dir"] as? String == "/Volumes/PT/Complete")
    #expect(call.arguments["peer-port"] as? Int == 65_535)
    #expect(call.arguments["peer-port-random-on-start"] as? Bool == false)
    #expect(call.arguments["port-forwarding-enabled"] as? Bool == true)
    #expect(call.arguments["utp-enabled"] as? Bool == false)
    #expect(call.arguments["encryption"] as? String == "required")
    #expect(call.arguments["peer-limit-global"] as? Int == 65_535)
    #expect(call.arguments["peer-limit-per-torrent"] as? Int == 1)
    #expect(call.arguments["download-queue-enabled"] as? Bool == false)
    #expect(call.arguments["download-queue-size"] as? Int == 0)
    #expect(call.arguments["seed-queue-enabled"] as? Bool == true)
    #expect(call.arguments["seed-queue-size"] as? Int == 10_000)
    #expect(call.arguments["incomplete-dir-enabled"] as? Bool == true)
    #expect(call.arguments["incomplete-dir"] as? String == "/Volumes/PT/Incomplete")
    #expect(call.arguments["rename-partial-files"] as? Bool == false)
    #expect(call.arguments["cache-size-mb"] as? Int == 0)
    #expect(call.arguments["dht-enabled"] == nil)
    #expect(call.arguments["pex-enabled"] == nil)
    #expect(call.arguments["lpd-enabled"] == nil)

    // Upper/lower accepted bounds.
    try await client.setSession(
      SessionUpdate(
        peerPort: 1,
        downloadQueueEnabled: true,
        downloadQueueSize: 1,
        cacheSizeMB: 4_096
      )
    )

    // Invalid bounds and paths must throw invalidArgument before RPC send.
    let invalidUpdates: [SessionUpdate] = [
      SessionUpdate(downloadDir: "   "),
      SessionUpdate(downloadDir: "/Volumes/PT\n/Bad"),
      SessionUpdate(downloadDir: "/Volumes/PT\0/Bad"),
      SessionUpdate(incompleteDirEnabled: true, incompleteDir: "   "),
      SessionUpdate(incompleteDirEnabled: false, incompleteDir: "/tmp\rbad"),
      SessionUpdate(peerPort: 0),
      SessionUpdate(peerPort: 65_536),
      SessionUpdate(peerLimitGlobal: 0),
      SessionUpdate(peerLimitGlobal: 65_536),
      SessionUpdate(peerLimitPerTorrent: 0),
      SessionUpdate(peerLimitPerTorrent: 65_536),
      SessionUpdate(downloadQueueSize: -1),
      SessionUpdate(downloadQueueSize: 10_001),
      SessionUpdate(downloadQueueEnabled: true, downloadQueueSize: 0),
      SessionUpdate(seedQueueSize: -1),
      SessionUpdate(seedQueueSize: 10_001),
      SessionUpdate(seedQueueEnabled: true, seedQueueSize: 0),
      SessionUpdate(cacheSizeMB: -1),
      SessionUpdate(cacheSizeMB: 4_097),
      SessionUpdate(diskCacheAutomatic: false),
      SessionUpdate(cacheSizeMB: 64, diskCacheAutomatic: true),
    ]

    let countBeforeInvalid = transport.calls.count
    for invalid in invalidUpdates {
      await #expect(throws: TransmissionRPCError.self) {
        try await client.setSession(invalid)
      }
    }
    #expect(transport.calls.count == countBeforeInvalid)
  }

  // MARK: - DaemonSettingsValidationPolicy

  @Test("DaemonSettingsValidationPolicy parses ranges and builds sanitized SessionUpdate")
  func testDaemonSettingsValidationPolicy() {
    #expect(DaemonSettingsValidationPolicy.normalizePath("  /Volumes/PT  ") == "/Volumes/PT")
    #expect(DaemonSettingsValidationPolicy.normalizePath("   ") == nil)
    #expect(DaemonSettingsValidationPolicy.normalizePath("/bad\npath") == nil)
    #expect(DaemonSettingsValidationPolicy.normalizePath("/bad\rpath") == nil)
    #expect(DaemonSettingsValidationPolicy.normalizePath("/bad\0path") == nil)

    #expect(DaemonSettingsValidationPolicy.parsePeerPort("1") == 1)
    #expect(DaemonSettingsValidationPolicy.parsePeerPort(" 65535 ") == 65_535)
    #expect(DaemonSettingsValidationPolicy.parsePeerPort("0") == nil)
    #expect(DaemonSettingsValidationPolicy.parsePeerPort("65536") == nil)

    #expect(DaemonSettingsValidationPolicy.parsePeerLimit("1") == 1)
    #expect(DaemonSettingsValidationPolicy.parsePeerLimit("65535") == 65_535)
    #expect(DaemonSettingsValidationPolicy.parsePeerLimit("0") == nil)
    #expect(DaemonSettingsValidationPolicy.parsePeerLimit("70000") == nil)

    #expect(DaemonSettingsValidationPolicy.parseQueueSize("1") == 1)
    #expect(DaemonSettingsValidationPolicy.parseQueueSize("10000") == 10_000)
    #expect(DaemonSettingsValidationPolicy.parseQueueSize("0") == nil)
    #expect(DaemonSettingsValidationPolicy.parseQueueSize("10001") == nil)

    #expect(DaemonSettingsValidationPolicy.parseCacheSizeMB("0") == 0)
    #expect(DaemonSettingsValidationPolicy.parseCacheSizeMB("4096") == 4_096)
    #expect(DaemonSettingsValidationPolicy.parseCacheSizeMB("-1") == nil)
    #expect(DaemonSettingsValidationPolicy.parseCacheSizeMB("4097") == nil)

    #expect(DaemonSettingsValidationPolicy.draftQueueSizeText(for: 0) == "")
    #expect(DaemonSettingsValidationPolicy.draftQueueSizeText(for: 5) == "5")

    // Disabled optional fields with empty/invalid text do not block unrelated edits.
    let disabledOptionalUpdate = DaemonSettingsValidationPolicy.buildSessionUpdate(
      downloadDir: " /Volumes/PT/Done ",
      incompleteDirEnabled: false,
      incompleteDir: "",
      renamePartialFiles: true,
      peerPortRandomOnStart: true,
      peerPortText: "not-a-port",
      portForwardingEnabled: true,
      utpEnabled: false,
      encryption: .required,
      peerLimitGlobalText: "300",
      peerLimitPerTorrentText: "80",
      downloadQueueEnabled: false,
      downloadQueueSizeText: "",
      seedQueueEnabled: false,
      seedQueueSizeText: "0",
      cacheSizeMBText: "16"
    )
    #expect(disabledOptionalUpdate != nil)
    #expect(disabledOptionalUpdate?.downloadDir == "/Volumes/PT/Done")
    #expect(disabledOptionalUpdate?.peerPort == nil)
    #expect(disabledOptionalUpdate?.peerPortRandomOnStart == true)
    #expect(disabledOptionalUpdate?.incompleteDir == nil)
    #expect(disabledOptionalUpdate?.downloadQueueSize == nil)
    #expect(disabledOptionalUpdate?.seedQueueSize == nil)
    #expect(disabledOptionalUpdate?.dhtEnabled == nil)
    #expect(disabledOptionalUpdate?.pexEnabled == nil)
    #expect(disabledOptionalUpdate?.lpdEnabled == nil)

    // Enabling incompleteDir or queues with empty/zero values must fail validation.
    #expect(
      !DaemonSettingsValidationPolicy.isValid(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: true,
        incompleteDir: "   ",
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: false,
        downloadQueueSizeText: "",
        seedQueueEnabled: false,
        seedQueueSizeText: "",
        cacheSizeMBText: "4"
      )
    )
    #expect(
      !DaemonSettingsValidationPolicy.isValid(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: true,
        downloadQueueSizeText: "0",
        seedQueueEnabled: false,
        seedQueueSizeText: "",
        cacheSizeMBText: "4"
      )
    )
  }

  @Test("buildSessionUpdate with baseline omits untouched qBittorrent modes")
  func testBuildSessionUpdateDiffsAgainstBaseline() async throws {
    let qbitBaseline = SessionConfig(
      version: "v5.2.2",
      downloadDir: "/Volumes/PT/Done",
      peerPort: 51413,
      peerPortRandomOnStart: false,
      portForwardingEnabled: false,
      utpEnabled: true,
      bittorrentProtocol: .utpOnly,
      encryption: .preferred,
      peerLimitGlobal: 200,
      peerLimitPerTorrent: 50,
      downloadQueueEnabled: true,
      downloadQueueSize: 5,
      seedQueueEnabled: true,
      seedQueueSize: 5,
      incompleteDirEnabled: false,
      incompleteDir: "",
      renamePartialFiles: false,
      cacheSizeMB: 0,
      diskCacheAutomatic: true
    )

    // Unrelated edit with full baseline params only emits renamePartialFiles.
    let unrelatedUpdate = try #require(
      DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        renamePartialFiles: true,
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        portForwardingEnabled: false,
        utpEnabled: true,
        encryption: .preferred,
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: true,
        downloadQueueSizeText: "5",
        seedQueueEnabled: true,
        seedQueueSizeText: "5",
        cacheSizeMBText: "0",
        bittorrentProtocol: .utpOnly,
        diskCacheAutomatic: true,
        baseline: qbitBaseline
      )
    )
    #expect(unrelatedUpdate.renamePartialFiles == true)
    #expect(unrelatedUpdate.utpEnabled == nil)
    #expect(unrelatedUpdate.bittorrentProtocol == nil)
    #expect(unrelatedUpdate.cacheSizeMB == nil)
    #expect(unrelatedUpdate.diskCacheAutomatic == nil)

    // Even when a caller omits the qBittorrent-specific args, baseline diffing protects them.
    let legacyCallerUnrelated = try #require(
      DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        renamePartialFiles: true,
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        portForwardingEnabled: false,
        utpEnabled: true,
        encryption: .preferred,
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: true,
        downloadQueueSizeText: "5",
        seedQueueEnabled: true,
        seedQueueSizeText: "5",
        cacheSizeMBText: "0",
        baseline: qbitBaseline
      )
    )
    #expect(legacyCallerUnrelated.renamePartialFiles == true)
    #expect(legacyCallerUnrelated.utpEnabled == nil)
    #expect(legacyCallerUnrelated.bittorrentProtocol == nil)
    #expect(legacyCallerUnrelated.cacheSizeMB == nil)
    #expect(legacyCallerUnrelated.diskCacheAutomatic == nil)

    // Switching automatic cache (-1) -> explicit 0 emits diskCacheAutomatic=false, cacheSizeMB=0.
    let disableCacheUpdate = try #require(
      DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        renamePartialFiles: false,
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        portForwardingEnabled: false,
        utpEnabled: true,
        encryption: .preferred,
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: true,
        downloadQueueSizeText: "5",
        seedQueueEnabled: true,
        seedQueueSizeText: "5",
        cacheSizeMBText: "0",
        bittorrentProtocol: .utpOnly,
        diskCacheAutomatic: false,
        baseline: qbitBaseline
      )
    )
    #expect(disableCacheUpdate.diskCacheAutomatic == false)
    #expect(disableCacheUpdate.cacheSizeMB == 0)
    #expect(disableCacheUpdate.bittorrentProtocol == nil)

    // Switching µTP-only (2) -> TCP+µTP (0) emits bittorrentProtocol=.tcpAndUTP.
    let protocolUpdate = try #require(
      DaemonSettingsValidationPolicy.buildSessionUpdate(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        renamePartialFiles: false,
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        portForwardingEnabled: false,
        utpEnabled: true,
        encryption: .preferred,
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: true,
        downloadQueueSizeText: "5",
        seedQueueEnabled: true,
        seedQueueSizeText: "5",
        cacheSizeMBText: "",
        bittorrentProtocol: .tcpAndUTP,
        diskCacheAutomatic: true,
        baseline: qbitBaseline
      )
    )
    #expect(protocolUpdate.bittorrentProtocol == .tcpAndUTP)
    #expect(protocolUpdate.utpEnabled == nil)
    #expect(protocolUpdate.diskCacheAutomatic == nil)
    #expect(protocolUpdate.cacheSizeMB == nil)

    // Draft dirty detection distinguishes auto vs 0 and µTP-only vs TCP+µTP.
    var changedProtocolDraft = DaemonSettingsDraft(from: qbitBaseline)
    changedProtocolDraft.bittorrentProtocol = .tcpAndUTP
    #expect(
      DaemonSettingsDraftPolicy.hasUnsavedChanges(
        draft: changedProtocolDraft,
        config: qbitBaseline
      )
    )
    var changedCacheDraft = DaemonSettingsDraft(from: qbitBaseline)
    changedCacheDraft.diskCacheAutomatic = false
    #expect(
      DaemonSettingsDraftPolicy.hasUnsavedChanges(
        draft: changedCacheDraft,
        config: qbitBaseline
      )
    )

    // Automatic cache bypasses numeric 0...4096 validation.
    #expect(
      DaemonSettingsValidationPolicy.isValid(
        downloadDir: "/Volumes/PT/Done",
        incompleteDirEnabled: false,
        incompleteDir: "",
        peerPortRandomOnStart: false,
        peerPortText: "51413",
        peerLimitGlobalText: "200",
        peerLimitPerTorrentText: "50",
        downloadQueueEnabled: false,
        downloadQueueSizeText: "",
        seedQueueEnabled: false,
        seedQueueSizeText: "",
        cacheSizeMBText: "",
        diskCacheAutomatic: true
      )
    )

    // Transmission session-set never encodes qBittorrent-only keys.
    let transport = DaemonSettingsMockTransport()
    let client = TransmissionRPCClient(profile: .defaultLocal, transport: transport)
    try await client.setSession(
      SessionUpdate(
        bittorrentProtocol: .utpOnly,
        renamePartialFiles: true,
        diskCacheAutomatic: true
      )
    )
    let call = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(call.arguments["rename-partial-files"] as? Bool == true)
    #expect(call.arguments["bittorrent_protocol"] == nil)
    #expect(call.arguments["bittorrentProtocol"] == nil)
    #expect(call.arguments["disk_cache"] == nil)
    #expect(call.arguments["diskCacheAutomatic"] == nil)
  }

  // MARK: - AppState.updateDaemonSettings

  @Test("AppState.updateDaemonSettings updates config, strips PT flags, and re-tests port")
  @MainActor
  func testAppStateUpdateDaemonSettingsAndPortRetest() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let remoteProfile = ServerProfile(name: "NAS", host: "192.168.1.25", port: 9091)
    let transport = DaemonSettingsMockTransport()
    let state = AppState(
      profiles: [remoteProfile],
      selectedProfileID: remoteProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    // Disconnected state no-ops cleanly.
    let disconnectedResult = await state.updateDaemonSettings(SessionUpdate(cacheSizeMB: 16))
    #expect(!disconnectedResult)
    #expect(transport.calls.isEmpty)

    // Connect and complete initial port check.
    await state.refresh(forceSessionFetch: true)
    try await Self.waitUntil { state.portReachability == .open }
    #expect(transport.calls.filter { $0.method == "port-test" }.count == 1)

    // Attempt update with accidental PT discovery flags: must strip dht/pex/lpd before RPC.
    transport.resetCalls()
    let updated = await state.updateDaemonSettings(
      SessionUpdate(
        dhtEnabled: true,
        pexEnabled: true,
        lpdEnabled: true,
        downloadDir: "  /Volumes/PT/Seedbox  ",
        peerPort: 55000,
        portForwardingEnabled: true,
        utpEnabled: false,
        encryption: .required,
        peerLimitGlobal: 400,
        peerLimitPerTorrent: 100,
        downloadQueueEnabled: true,
        downloadQueueSize: 8,
        seedQueueEnabled: true,
        seedQueueSize: 20,
        incompleteDirEnabled: true,
        incompleteDir: "  /Volumes/PT/Incomplete  ",
        renamePartialFiles: false,
        cacheSizeMB: 32
      )
    )
    #expect(updated)
    #expect(!state.isUpdatingDaemonSettings)
    #expect(state.actionNotice?.style == .success)
    #expect(state.sessionConfig?.downloadDir == "/Volumes/PT/Seedbox")
    #expect(state.sessionConfig?.peerPort == 55_000)
    #expect(state.sessionConfig?.portForwardingEnabled == true)
    #expect(state.sessionConfig?.utpEnabled == false)
    #expect(state.sessionConfig?.encryption == .required)
    #expect(state.sessionConfig?.peerLimitGlobal == 400)
    #expect(state.sessionConfig?.peerLimitPerTorrent == 100)
    #expect(state.sessionConfig?.downloadQueueSize == 8)
    #expect(state.sessionConfig?.seedQueueEnabled == true)
    #expect(state.sessionConfig?.seedQueueSize == 20)
    #expect(state.sessionConfig?.incompleteDirEnabled == true)
    #expect(state.sessionConfig?.incompleteDir == "/Volumes/PT/Incomplete")
    #expect(state.sessionConfig?.renamePartialFiles == false)
    #expect(state.sessionConfig?.cacheSizeMB == 32)
    #expect(state.sessionConfig?.isPTSafe == true)

    let setCall = try #require(transport.calls.first(where: { $0.method == "session-set" }))
    #expect(setCall.arguments["dht-enabled"] == nil)
    #expect(setCall.arguments["pex-enabled"] == nil)
    #expect(setCall.arguments["lpd-enabled"] == nil)
    #expect(setCall.arguments["download-dir"] as? String == "/Volumes/PT/Seedbox")

    // Changing peerPort triggers a fresh port-test.
    try await Self.waitUntil {
      transport.calls.contains(where: { $0.method == "port-test" })
        && state.portReachability == .open
    }
    #expect(transport.calls.filter { $0.method == "port-test" }.count == 1)

    // Changing only portForwardingEnabled (without peerPort change) also re-triggers port-test.
    transport.resetCalls()
    let upnpUpdated = await state.updateDaemonSettings(
      SessionUpdate(portForwardingEnabled: false)
    )
    #expect(upnpUpdated)
    try await Self.waitUntil {
      transport.calls.contains(where: { $0.method == "port-test" })
        && state.portReachability == .open
    }
    #expect(transport.calls.filter { $0.method == "port-test" }.count == 1)

    // If daemon reports unsafe after session-set, defense-in-depth re-enforces PT Safe Mode.
    transport.resetCalls()
    transport.setForceUnsafeAfterSet(true)
    let healed = await state.updateDaemonSettings(SessionUpdate(cacheSizeMB: 64))
    #expect(healed)
    #expect(state.sessionConfig?.isPTSafe == true)
    #expect(transport.calls.filter { $0.method == "session-set" }.count == 2)
  }

  @Test("AppState.updateDaemonSettings validates inputs, redacts RPC errors, and handles switch")
  @MainActor
  func testAppStateDaemonValidationErrorRedactionAndProfileSwitch() async throws {
    let (defaults, suiteName) = try Self.makeIsolatedDefaults()
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let firstProfile = ServerProfile(name: "Server A", host: "192.168.1.30", port: 9091)
    let secondProfile = ServerProfile(name: "Server B", host: "192.168.1.31", port: 9091)
    let transport = DaemonSettingsMockTransport()
    let state = AppState(
      profiles: [firstProfile, secondProfile],
      selectedProfileID: firstProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refresh(forceSessionFetch: true)
    #expect(state.connectionState.isConnected)

    // Validation failure emits error notice without sending session-set.
    transport.resetCalls()
    let invalidResult = await state.updateDaemonSettings(SessionUpdate(peerPort: 0))
    #expect(!invalidResult)
    #expect(!state.isUpdatingDaemonSettings)
    #expect(state.actionNotice?.style == .error)
    #expect(transport.calls.filter { $0.method == "session-set" }.isEmpty)

    // Leading/trailing newlines in paths must fail validation before trimming.
    let newlinePathResult = await state.updateDaemonSettings(
      SessionUpdate(downloadDir: "/Volumes/PT/Seedbox\n")
    )
    #expect(!newlinePathResult)
    #expect(state.actionNotice?.style == .error)
    #expect(transport.calls.filter { $0.method == "session-set" }.isEmpty)

    // RPC error with sensitive passkey URL is redacted in actionNotice.
    transport.setFailMethod(
      "session-set",
      result: "error from https://tracker.example.invalid/announce?passkey=secret999token"
    )
    let rpcFailed = await state.updateDaemonSettings(SessionUpdate(cacheSizeMB: 16))
    #expect(!rpcFailed)
    #expect(!state.isUpdatingDaemonSettings)
    #expect(state.actionNotice?.style == .error)
    #expect(state.actionNotice?.message.contains("secret999token") == false)
    #expect(state.actionNotice?.message.contains("REDACTED") == true)

    // Concurrent updateGlobalBandwidth must not clear isUpdatingDaemonSettings prematurely.
    transport.setFailMethod("session-set", result: nil)
    transport.holdNextSessionSet()
    let concurrentDaemonTask = Task {
      await state.updateDaemonSettings(SessionUpdate(cacheSizeMB: 64))
    }
    await transport.waitUntilSessionSetHeld()
    #expect(state.isUpdatingDaemonSettings)

    let bwUpdated = await state.updateGlobalBandwidth(SessionUpdate(speedLimitDown: 1_000))
    #expect(bwUpdated)
    #expect(state.isUpdatingDaemonSettings)

    transport.releaseHeldSessionSet()
    let daemonDone = await concurrentDaemonTask.value
    #expect(daemonDone)
    #expect(!state.isUpdatingDaemonSettings)

    // Profile switch while session-set is in flight clears flag and ignores stale completion.
    transport.holdNextSessionSet()
    let inFlightTask = Task {
      await state.updateDaemonSettings(SessionUpdate(cacheSizeMB: 128))
    }
    await transport.waitUntilSessionSetHeld()
    #expect(state.isUpdatingDaemonSettings)

    state.selectProfile(secondProfile.id)
    #expect(!state.isUpdatingDaemonSettings)
    #expect(state.sessionConfig == nil)

    transport.releaseHeldSessionSet()
    let staleResult = await inFlightTask.value
    #expect(!staleResult)
    #expect(!state.isUpdatingDaemonSettings)
    #expect(state.sessionConfig == nil)
  }

  // MARK: - Localization

  @Test("PeerEncryptionMode and SettingsTab.daemon localize in English, Spanish, and Chinese")
  func testDaemonSettingsLocalization() {
    L10n.withLanguageMode(.english) {
      #expect(SettingsTab.daemon.localizedTitle(for: .english) == "Daemon")
      #expect(PeerEncryptionMode.required.label == "Required")
      #expect(PeerEncryptionMode.preferred.label == "Preferred")
      #expect(PeerEncryptionMode.tolerated.label == "Tolerated")
      for mode in PeerEncryptionMode.allCases {
        #expect(!mode.subtitle.isEmpty)
      }
      #expect(PeerEncryptionMode.required.subtitle.contains("ISP"))
    }

    L10n.withLanguageMode(.spanish) {
      #expect(SettingsTab.daemon.localizedTitle(for: .spanish) == "Daemon")
      #expect(PeerEncryptionMode.required.label == "Requerido")
      #expect(PeerEncryptionMode.preferred.label == "Preferido")
      #expect(PeerEncryptionMode.tolerated.label == "Tolerado")
      for mode in PeerEncryptionMode.allCases {
        #expect(!mode.subtitle.isEmpty)
        #expect(mode.subtitle != mode.rawValue)
      }
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(SettingsTab.daemon.localizedTitle(for: .simplifiedChinese) == "后台服务")
      #expect(PeerEncryptionMode.required.label == "必须加密")
      #expect(PeerEncryptionMode.preferred.label == "优先加密")
      #expect(PeerEncryptionMode.tolerated.label == "允许明文")
      for mode in PeerEncryptionMode.allCases {
        #expect(!mode.subtitle.isEmpty)
        #expect(mode.subtitle != mode.rawValue)
      }
    }
  }
}
