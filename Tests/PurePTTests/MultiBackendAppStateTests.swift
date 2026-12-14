import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class MockMultiBackendTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedPaths: [String] = []
  private var ridCounter = 0
  private var mainDataHook: (@Sendable (Int) async -> Void)?

  var onMainData: (@Sendable (Int) async -> Void)? {
    get { lock.withLock { mainDataHook } }
    set { lock.withLock { mainDataHook = newValue } }
  }

  func recordedPathsSnapshot() -> [String] {
    lock.withLock { recordedPaths }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let fallbackURL = URL(string: "http://127.0.0.1:8080") else {
      preconditionFailure("Invalid fallback URL")
    }
    let url = request.url ?? fallbackURL
    let path = url.path
    lock.withLock { recordedPaths.append(path) }

    func http(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
      guard
        let response = HTTPURLResponse(
          url: url,
          statusCode: status,
          httpVersion: "HTTP/1.1",
          headerFields: headers
        )
      else {
        preconditionFailure("Failed to construct HTTPURLResponse for \(url)")
      }
      return response
    }

    if path.hasSuffix("/auth/login") {
      return (
        Data("Ok.".utf8),
        http(200, headers: ["Set-Cookie": "SID=mock-appstate-sid; Path=/"])
      )
    }

    if path.hasSuffix("/app/preferences") {
      let json = #"{"save_path":"/downloads","dht":false,"pex":false,"lsd":false}"#
      return (Data(json.utf8), http(200))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), http(200))
    }
    if path.hasSuffix("/app/version") {
      return (Data("v5.0.3".utf8), http(200))
    }
    if path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), http(200))
    }
    if path.hasSuffix("/transfer/info") {
      let json = #"{"dl_info_speed":512,"up_info_speed":1024,"connection_status":"connected"}"#
      return (Data(json.utf8), http(200))
    }
    if path.hasSuffix("/torrents/info") {
      return (Data("[]".utf8), http(200))
    }
    if path.hasSuffix("/torrents/add") {
      return (Data("Ok.".utf8), http(200))
    }
    if path.hasSuffix("/sync/maindata") {
      let queryRid =
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "rid" })?.value
        .flatMap(Int.init) ?? 0
      if let hook = onMainData {
        await hook(queryRid)
      }
      let hash = String(repeating: "e", count: 40)
      let currentRid = lock.withLock { () -> Int in
        ridCounter += 1
        return ridCounter
      }
      if (url.query ?? "").contains("rid=0") {
        let json = """
          {
            "rid": \(currentRid),
            "full_update": true,
            "torrents": {
              "\(hash)": {
                "name": "Debian 12",
                "state": "uploading",
                "progress": 1.0,
                "size": 4096,
                "total_size": 4096,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": 1024,
                "ratio": 1.5,
                "uploaded": 6144,
                "downloaded": 4096,
                "eta": -1,
                "save_path": "/downloads",
                "added_on": 1700000000,
                "tracker": "https://pt.example.org/announce?passkey=secret",
                "tags": "linux"
              }
            },
            "server_state": {
              "dl_info_speed": 0,
              "up_info_speed": 1024,
              "alltime_dl": 4096,
              "alltime_ul": 6144,
              "free_space_on_disk": 500000
            }
          }
          """
        return (Data(json.utf8), http(200))
      }
      let deltaJSON = """
        {
          "rid": \(currentRid),
          "torrents": {
            "\(hash)": {
              "upspeed": 2048
            }
          },
          "server_state": {
            "up_info_speed": 2048
          }
        }
        """
      return (Data(deltaJSON.utf8), http(200))
    }

    // Transmission JSON-RPC endpoint fallback for switching tests
    if path.hasSuffix("/transmission/rpc") {
      let bodyStr = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
      if bodyStr.contains("session-get") {
        let json = """
          {
            "result": "success",
            "arguments": {
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false
            }
          }
          """
        return (Data(json.utf8), http(200))
      }
      if bodyStr.contains("session-stats") {
        let json = """
          {
            "result": "success",
            "arguments": {
              "activeTorrentCount": 0,
              "downloadSpeed": 0,
              "pausedTorrentCount": 0,
              "torrentCount": 0,
              "uploadSpeed": 0
            }
          }
          """
        return (Data(json.utf8), http(200))
      }
      return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), http(200))
    }

    return (Data("{}".utf8), http(200))
  }

  func paths() -> [String] {
    lock.withLock { recordedPaths }
  }
}

@Suite("Multi-Backend AppState, Policy & Diagnostics Tests")
struct MultiBackendAppStateTests {
  @Test(
    "ServerProfileDraftPolicy.applyingEngineChange updates defaults and preserves custom values")
  func applyingEngineChangeDefaultsAndPreservation() {
    let defaultTR = ServerProfile(
      name: "Server",
      host: "192.168.1.50",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    let switchedToQB = ServerProfileDraftPolicy.applyingEngineChange(
      to: defaultTR,
      portText: "9091",
      newEngine: .qbittorrent
    )
    #expect(switchedToQB.profile.engine == .qbittorrent)
    #expect(switchedToQB.profile.port == 8080)
    #expect(switchedToQB.portText == "8080")
    #expect(switchedToQB.profile.rpcPath == "/api/v2")

    let customQB = ServerProfile(
      name: "Custom qB",
      host: "seedbox.example.com",
      port: 8443,
      rpcPath: "/qb/api/v2",
      engine: .qbittorrent
    )
    let switchedBack = ServerProfileDraftPolicy.applyingEngineChange(
      to: customQB,
      portText: "8443",
      newEngine: .transmission
    )
    #expect(switchedBack.profile.engine == .transmission)
    #expect(switchedBack.profile.port == 8443)
    #expect(switchedBack.portText == "8443")
    #expect(switchedBack.profile.rpcPath == "/qb/api/v2")
  }

  @Test("AppState polls qBittorrent profile and switches engines cleanly")
  @MainActor
  func appStateQBittorrentRefreshAndSwitch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MultiBackendAppState")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "Remote qB",
      host: "192.168.1.99",
      port: 8080,
      rpcPath: "/api/v2",
      username: "admin",
      password: "pw",
      engine: .qbittorrent
    )
    let trProfile = ServerProfile(
      id: UUID(),
      name: "Remote TR",
      host: "192.168.1.100",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )

    let transport = MockMultiBackendTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)
    appState.addProfile(trProfile, selectImmediately: false)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState == .connected)
    #expect(appState.torrents.count == 1)
    #expect(appState.torrents.first?.name == "Debian 12")
    #expect(appState.sessionConfig?.version == "v5.0.3")
    #expect(appState.liveRPCClientForIntents.engineKind == .qbittorrent)

    // Incremental delta poll
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.torrents.first?.rateUpload == 2048)

    // Switch to Transmission profile
    appState.selectProfile(trProfile.id)
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.liveRPCClientForIntents.engineKind == .transmission)
    #expect(appState.torrents.isEmpty)
    #expect(appState.sessionConfig?.version == "4.0.6")
  }

  @Test("PurePTIntentService executes getTransferStatus against qBittorrent profile")
  func intentServiceQBittorrentSupport() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MultiBackendIntents")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "Seedbox qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(userDefaults: defaults),
      transportFactory: { transport },
      liveProfileProvider: { _ in qbProfile },
      livePTSafeModeProvider: { true }
    )

    let outcome = try await service.getTransferStatus(forProfileID: qbProfile.id)
    #expect(outcome.entity.uploadSpeedBytesPerSecond == 1024)
    #expect(outcome.entity.downloadSpeedBytesPerSecond == 512)
  }

  @Test("DiagnosticsBuilder formats qBittorrent engine without leaking host or credentials")
  func diagnosticsQBittorrentFormatting() {
    let input = DiagnosticsInput(
      appVersion: "1.5.0",
      appBuildNumber: "100",
      environment: DiagnosticsEnvironment(
        macOSVersion: "15.0",
        cpuArchitecture: "arm64",
        language: "en_US"
      ),
      profileKind: .remote,
      engineKind: .qbittorrent,
      connectionKind: .connected,
      daemonVersion: "v5.0.3",
      rpcVersion: 0,
      ptSafeModeEnabled: true,
      isDaemonPTSafe: true,
      appearanceLabel: "Follow System",
      viewModeLabel: "Cards (Comfortable)",
      lastErrorCategory: .none
    )
    let report = DiagnosticsBuilder.build(from: input)
    #expect(report.transmissionFieldValue == "qBittorrent v5.0.3 (Remote)")
  }

  @Test("AppState location capability and move(move: false) guard on qBittorrent")
  @MainActor
  func locationCapabilityAndGuardOnQBittorrent() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MultiBackendLocation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let trProfile = ServerProfile(
      id: UUID(),
      name: "TR",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )

    let transport = MockMultiBackendTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)
    appState.addProfile(trProfile, selectImmediately: false)

    #expect(!appState.supportsLocationChangeWithoutMove)
    let sampleTorrent = Torrent(
      id: TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
      name: "Sample",
      status: .seed,
      percentDone: 1.0,
      totalSize: 100,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 100,
      downloadedEver: 100,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000
    )

    do {
      try await appState.moveTorrents([sampleTorrent], to: "/new-dir", move: false)
      Issue.record("Expected moveTorrents(move: false) to throw on qBittorrent")
    } catch TransmissionRPCError.invalidArgument {
      // Expected.
    }
    #expect(!transport.recordedPathsSnapshot().contains { $0.hasSuffix("/torrents/setLocation") })

    appState.selectProfile(trProfile.id)
    #expect(appState.supportsLocationChangeWithoutMove)
  }

  @Test("Discarding qBittorrent delta in AppState.refresh sets pendingForceFullSync")
  @MainActor
  func discardedQBittorrentDeltaSetsForceFullSync() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MultiBackendDeltaGuard")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState == .connected)

    // Bump refreshGeneration mid-flight during the next delta refresh so it is discarded.
    transport.onMainData = { rid in
      if rid > 0 {
        await MainActor.run {
          appState.bumpRefreshGenerationForTesting()
        }
      }
    }
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    transport.onMainData = nil

    // Next refresh must send rid=0 full sync because pendingForceFullSync was set.
    let ridRecorder = LockedRidRecorder()
    transport.onMainData = { rid in
      ridRecorder.append(rid)
    }
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(ridRecorder.snapshot().contains(0))
  }

  @Test("AppState add-torrent notice redacts passkeys from AddTorrentResult.name")
  @MainActor
  func addTorrentNoticeRedactsPasskey() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MultiBackendRedact")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)

    let passkeyURL = "https://tracker.example/download.php?id=1&passkey=secretpasskey123456"
    _ = try await appState.addTorrent(
      filenameOrMagnet: passkeyURL,
      downloadDir: nil,
      paused: false,
      labels: [],
      refreshAfterAdd: false
    )
    let noticeText = appState.actionNotice?.message ?? ""
    #expect(!noticeText.contains("secretpasskey123456"))
  }
}

private final class LockedRidRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var rids: [Int] = []

  func append(_ rid: Int) {
    lock.withLock { rids.append(rid) }
  }

  func snapshot() -> [Int] {
    lock.withLock { rids }
  }
}
