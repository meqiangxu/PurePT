import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class MockMultiBackendTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedPaths: [String] = []
  private var ridCounter = 0
  private var seeders = 8
  var trackerSeeders: Int {
    get { lock.withLock { seeders } }
    set { lock.withLock { seeders = newValue } }
  }
  private var includeSecondary = true
  var includeSecondaryTracker: Bool {
    get { lock.withLock { includeSecondary } }
    set { lock.withLock { includeSecondary = newValue } }
  }
  private var seedingTimeSeconds = 0
  var seedingTime: Int {
    get { lock.withLock { seedingTimeSeconds } }
    set { lock.withLock { seedingTimeSeconds = newValue } }
  }
  private var torrentRatioValue = 1.5
  var torrentRatio: Double {
    get { lock.withLock { torrentRatioValue } }
    set { lock.withLock { torrentRatioValue = newValue } }
  }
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
    if path.hasSuffix("/torrents/trackers") {
      let secondary =
        includeSecondaryTracker
        ? """
        ,{"url":"https://secondary.test/announce","status":2,"tier":1,
         "num_seeds":\(trackerSeeders)}
        """
        : ""
      let json = """
        [{"url":"https://pt.example.org/announce?passkey=secret","status":2,"tier":0}\(secondary)]
        """
      return (Data(json.utf8), http(200))
    }
    if path.hasSuffix("/torrents/info") {
      let hash = String(repeating: "e", count: 40)
      let json = """
        [{
          "hash": "\(hash)",
          "name": "Debian 12",
          "state": "uploading",
          "progress": 1.0,
          "size": 4096,
          "total_size": 4096,
          "amount_left": 0,
          "dlspeed": 0,
          "upspeed": 1024,
          "ratio": \(torrentRatio),
          "seeding_time": \(seedingTime),
          "uploaded": 6144,
          "downloaded": 4096,
          "eta": -1,
          "save_path": "/downloads",
          "added_on": 1700000000,
          "tracker": "https://pt.example.org/announce?passkey=secret",
          "trackers_count": 2,
          "tags": "linux"
        }]
        """
      return (Data(json.utf8), http(200))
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
                "ratio": \(torrentRatio),
                "seeding_time": \(seedingTime),
                "uploaded": 6144,
                "downloaded": 4096,
                "eta": -1,
                "save_path": "/downloads",
                "added_on": 1700000000,
                "tracker": "https://pt.example.org/announce?passkey=secret",
                "trackers_count": 2,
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

  @Test(
    "Polling reuses linked tracker details but deletion rechecks the latest seed count",
    arguments: [false, true]
  )
  @MainActor
  func linkedReclaimRevalidation(overlappingScan: Bool) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "LinkedReclaim")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = ServerProfile(
      name: "Remote qB", host: "192.168.1.99", port: 8080,
      rpcPath: "/api/v2", engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    // A minute rollover invalidates in-flight reports independently of tracker changes.
    let now = Date(timeIntervalSince1970: 1_760_000_040)
    let state = AppState(
      profiles: [profile], selectedProfileID: profile.id, transport: transport,
      userDefaults: defaults, autoStartPolling: false,
      nowProvider: { now }
    )
    let link = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    state.hitAndRunPolicy = HitAndRunPolicy(trackerOverrides: [link])
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "Site", hostRules: [TrackerHostRule(host: "secondary.test")],
        linkedHitAndRunOverrideID: link.id
      )
    ]
    state.reclaimCriteria = ReclaimCriteria(minInactiveDays: 0, minSizeBytes: 0, minSeeders: 5)
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    // A previous empty-inventory scan is finishing while this report is requested.
    let stale = Task { @MainActor in
      state.removalReclaimer.trackerRefresh = nil
      return false
    }
    state.removalReclaimer.trackerRefresh = (state.connectionEpoch, [], stale)
    let first = try #require(await state.loadReclaimReport())
    let target = try #require(first.candidates.first?.torrent)
    state.reclaimCriteria.minRatio = 0.5
    let report = try #require(await state.loadReclaimReport())
    #expect(transport.paths().filter { $0.hasSuffix("/torrents/trackers") }.count == 1)
    let request = try #require(state.makeReclaimRemovalRequest(for: [target.id], in: report))
    let key = state.removalSafetyKey(for: request)
    transport.trackerSeeders = 1
    if overlappingScan {
      // Simulate an older whole-library scan finishing after the action fetched one seed.
      state.removalReclaimer.trackerSnapshot = nil
      let older = Task { @MainActor in
        let deadline = ContinuousClock.now + .seconds(3)
        while state.torrents.first?.trackerStats.last?.seederCount != 1 {
          guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
          await Task.yield()
        }
        state.torrents = [target]
        return true
      }
      state.removalReclaimer.trackerRefresh = (state.connectionEpoch, [target.id], older)
      await state.removeTorrents([target], deleteLocalData: false, verifiedKey: key)
      #expect(await older.value)
    } else {
      await state.removeTorrents([target], deleteLocalData: false, verifiedKey: key)
    }
    #expect(transport.paths().filter { $0.hasSuffix("/torrents/trackers") }.count >= 2)
    #expect(!transport.paths().contains { $0.hasSuffix("/torrents/delete") })
  }

  @Test("qBittorrent GUI actions verify secondary tracker protection", arguments: [true, false])
  @MainActor
  func verifyLinkedTrackerActions(removing: Bool) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "LinkedActions")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = ServerProfile(
      name: "Remote qB", host: "192.168.1.99", port: 8080,
      rpcPath: "/api/v2", engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    let state = AppState(
      profiles: [profile], selectedProfileID: profile.id, transport: transport,
      userDefaults: defaults, autoStartPolling: false
    )
    let strict = TrackerHitAndRunOverride(
      trackerHost: "main.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: 2)
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      confirmBeforePausingProtected: true, trackerOverrides: [strict]
    )
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "Site", hostRules: [TrackerHostRule(host: "secondary.test")],
        linkedHitAndRunOverrideID: strict.id
      )
    ]
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let target = try #require(state.torrents.first)
    if removing {
      state.confirmBeforeDelete = false
      await state.removeTorrents([target], deleteLocalData: false)
      #expect(state.pendingRemoval?.torrentIDs == [target.id])
    } else {
      await state.pauseNonProtectedTorrents()
      await state.pauseTorrents([target])
      #expect(state.pendingPauseConfirmation == .single(torrentID: target.id))
    }
    #expect(transport.paths().contains { $0.hasSuffix("/torrents/trackers") })
    #expect(
      !transport.paths().contains {
        $0.hasSuffix("/torrents/delete") || $0.hasSuffix("/torrents/pause")
          || $0.hasSuffix("/torrents/stop")
      })
  }

  @Test("Missing secondary qBittorrent tracker row blocks GUI pause and remove until resolved")
  @MainActor
  func missingSecondaryTrackerBlocksLinkedGUIActions() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "MissingSecondary")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let profile = ServerProfile(
      name: "Remote qB", host: "192.168.1.99", port: 8080,
      rpcPath: "/api/v2", engine: .qbittorrent
    )
    let transport = MockMultiBackendTransport()
    transport.seedingTime = 80 * 3600
    transport.torrentRatio = 0.2
    transport.includeSecondaryTracker = false
    let state = AppState(
      profiles: [profile], selectedProfileID: profile.id, transport: transport,
      userDefaults: defaults, autoStartPolling: false
    )
    let strict = TrackerHitAndRunOverride(
      trackerHost: "main.test", rule: HitAndRunRule(minimumSeedHours: 168, targetRatio: 2)
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 0.1),
      confirmBeforePausingProtected: true,
      trackerOverrides: [strict]
    )
    state.trackerProfiles = [
      TrackerProfile(
        displayName: "Site", hostRules: [TrackerHostRule(host: "secondary.test")],
        linkedHitAndRunOverrideID: strict.id
      )
    ]
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let target = try #require(state.torrents.first)
    state.confirmBeforeDelete = false

    await state.pauseNonProtectedTorrents()
    await state.pauseTorrents([target])
    await state.pauseAllTorrents()
    await state.removeTorrents([target], deleteLocalData: false)
    #expect(state.pendingPauseConfirmation == nil)
    #expect(state.pendingRemoval == nil)
    #expect(
      !transport.paths().contains {
        $0.hasSuffix("/torrents/delete") || $0.hasSuffix("/torrents/pause")
          || $0.hasSuffix("/torrents/stop")
      }
    )

    // Once the secondary tracker row is returned, protection is enforced.
    transport.includeSecondaryTracker = true
    await state.removeTorrents([target], deleteLocalData: false)
    #expect(state.pendingRemoval?.torrentIDs == [target.id])
    state.pendingRemoval = nil
    await state.pauseTorrents([target])
    #expect(state.pendingPauseConfirmation == .single(torrentID: target.id))
    #expect(
      !transport.paths().contains {
        $0.hasSuffix("/torrents/delete") || $0.hasSuffix("/torrents/pause")
          || $0.hasSuffix("/torrents/stop")
      }
    )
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

  @Test(
    "PT Safe Mode fail-closed blocks qBittorrent start, add, watch folder, and resumeAll intent")
  @MainActor
  func qbitPTSafeModeFailClosedWorkflows() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitPTSafeFailClosed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qBit Unsafe",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = ConfigurableQBitWorkflowTransport()
    transport.setPTSafe(false)

    let appState = AppState(
      profiles: [qbProfile],
      selectedProfileID: qbProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.sessionConfig?.isPTSafe == false)

    // startTorrents & startAllTorrents block transfer when unsafe
    let targetTorrent = try #require(appState.torrents.first)
    await appState.startTorrents([targetTorrent])
    await appState.startAllTorrents()
    #expect(!transport.recordedPaths().contains { $0.hasSuffix("/torrents/start") })
    #expect(appState.actionNotice?.style == .warning)

    // addTorrent (magnet) & handleWatchFolderDiscovered block active add when unsafe
    _ = try? await appState.addTorrent(
      filenameOrMagnet:
        "magnet:?xt=urn:btih:\(ConfigurableQBitWorkflowTransport.sampleHash)&dn=Blocked",
      downloadDir: "/downloads",
      paused: false,
      labels: []
    )
    #expect(!transport.recordedPaths().contains { $0.hasSuffix("/torrents/add") })

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "qbit-watch-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let torrentFile = tempDir.appendingPathComponent("sample.torrent")
    let infoDict = Data("d4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e".utf8)
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))
    try torrentBytes.write(to: torrentFile)

    appState.watchFolderSettings.isEnabled = true
    appState.watchFolderSettings.importMode = .autoAdd
    appState.watchFolderSettings.autoAddPaused = false
    await appState.handleWatchFolderDiscovered([torrentFile])
    #expect(!transport.recordedPaths().contains { $0.hasSuffix("/torrents/add") })

    // PurePTIntentService.resumeAllTorrents fails closed when unsafe, succeeds once safe
    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(userDefaults: defaults),
      transportFactory: { transport },
      liveProfileProvider: { _ in qbProfile },
      livePTSafeModeProvider: { true }
    )
    do {
      _ = try await service.resumeAllTorrents()
      Issue.record("Expected resumeAllTorrents to fail closed when qBittorrent is unsafe")
    } catch {
      #expect(!transport.recordedPaths().contains { $0.hasSuffix("/torrents/start") })
    }

    transport.setPTSafe(true)
    let resumed = try await service.resumeAllTorrents()
    #expect(resumed.serverName == qbProfile.name)
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/start") })
  }

  @Test("Turtle Mode and H&R-protected pauseAllTorrents work on qBittorrent")
  @MainActor
  func qbitTurtleModeAndHitAndRunPauseAll() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitTurtleHR")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = ConfigurableQBitWorkflowTransport()
    let appState = AppState(
      profiles: [qbProfile],
      selectedProfileID: qbProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    defer { appState.stopPolling() }
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)

    await appState.setTurtleModeEnabled(true)
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/transfer/toggleSpeedLimitsMode") })

    let service = PurePTIntentService(
      profileStore: PurePTIntentProfileStore(userDefaults: defaults),
      transportFactory: { transport },
      liveProfileProvider: { _ in qbProfile },
      livePTSafeModeProvider: { true }
    )
    let turtleOutcome = try await service.setTurtleMode(.toggle)
    #expect(turtleOutcome.isEnabled == false)

    // sampleHash is seeding with low ratio & short seeding time (H&R protected), secondHash is not
    let pauseOutcome = try await service.pauseAllTorrents(skipHitAndRunProtected: true)
    #expect(pauseOutcome.pausedCount == 1)
    let stopBodies = transport.recordedBodies(forSuffix: "/torrents/stop")
    #expect(stopBodies.contains { $0.contains(ConfigurableQBitWorkflowTransport.secondHash) })
    #expect(!stopBodies.contains { $0.contains(ConfigurableQBitWorkflowTransport.sampleHash) })
  }

  @Test("RSS auto-add, tracker editing, collision checks, and inspector loading on qBittorrent")
  @MainActor
  func qbitRSSSTrackersCollisionAndInspector() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitWorkflows")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let transport = ConfigurableQBitWorkflowTransport()
    let rssTransport = StubRSSFeedTransport()

    let appState = AppState(
      profiles: [qbProfile],
      selectedProfileID: qbProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      rssHTTPTransport: rssTransport
    )
    defer { appState.stopPolling() }
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)

    let feed = RSSFeed(name: "Linux", redactedURLPreview: "https://example.invalid/feed.xml")
    appState.rssFeeds = [feed]
    let item = RSSFeedItem(
      id: "item-1",
      title: "Ubuntu.24.04",
      downloadURL: "https://example.invalid/ubuntu.torrent",
      publishedAt: Date()
    )
    let addedRSS = await appState.addRSSItemNow(feedID: feed.id, item: item, matchedRule: nil)
    #expect(addedRSS)
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/add") })

    let targetTorrent = try #require(appState.torrents.first)
    let primaryTracker = try #require(targetTorrent.trackerStats.first)
    try await appState.addTracker(
      announce: "https://new.example.org/announce",
      to: targetTorrent
    )
    try await appState.replaceTracker(
      trackerID: primaryTracker.id,
      expectedAnnounce: primaryTracker.announce,
      newAnnounce: "https://replaced.example.org/announce",
      in: targetTorrent
    )
    await appState.removeTracker(
      trackerID: primaryTracker.id,
      expectedAnnounce: primaryTracker.announce,
      from: targetTorrent
    )
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/addTrackers") })
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/editTracker") })
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/removeTrackers") })

    let collisionResult = await appState.fetchCandidateFilesForCollisionCheck(
      targets: [targetTorrent]
    )
    #expect(collisionResult.filesByTorrentID[targetTorrent.id]?.count == 1)
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/files") })

    appState.selectedTorrentIDs = [targetTorrent.id]
    await appState.refreshSelectedTorrentInspectorDetails(
      forcePiecesFetch: true,
      forceFileStatsFetch: true
    )
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/trackers") })
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/properties") })
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/sync/torrentPeers") })
    #expect(transport.recordedPaths().contains { $0.hasSuffix("/torrents/pieceStates") })
  }

  @Test("qBittorrent collision check uses bounded concurrency, fails closed, and handles switch")
  @MainActor
  func qBittorrentRemovalCollisionCheckUsesBoundedConcurrencyAndFailsClosed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue176-qb-appstate-collision"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profileA = ServerProfile(
      name: "qB A",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let profileB = ServerProfile(
      name: "qB B",
      host: "127.0.0.2",
      port: 8081,
      rpcPath: "/api/v2",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )

    let hashes = (0..<25).map { String(format: "%040x", $0 + 1) }
    let transport = DelayedQBitCollisionAppTransport(hashes: hashes)
    let appState = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(appState.torrents.count == 25)
    let target = try #require(appState.torrents.first { $0.id == TorrentID(hashes[0]) })

    // 1. Full 25-candidate collision check runs concurrently within cap and maps all IDs.
    let result = await appState.fetchCandidateFilesForCollisionCheck(targets: [target])
    #expect(result.status == .succeeded)
    #expect(!result.didFailClosed)
    #expect(result.filesByTorrentID.count == 25)
    let afterSuccess = transport.snapshot()
    #expect(afterSuccess.peakFileListConcurrency >= 2)
    #expect(
      afterSuccess.peakFileListConcurrency <= QBittorrentBackend.maxConcurrentFileListRequests
    )
    let report = appState.crossSeedCollisions(
      for: [target],
      extraFilesByTorrentID: result.filesByTorrentID
    )
    #expect(report.hasCollisions)
    #expect(report.collisions.contains { $0.id == TorrentID(hashes[1]) })

    // 2. Empty file list on a sibling fails closed conservatively as .incomplete.
    transport.setEmptyHash(hashes[2])
    let incomplete = await appState.fetchCandidateFilesForCollisionCheck(targets: [target])
    #expect(incomplete.status == .incomplete)
    #expect(incomplete.didFailClosed)
    transport.setEmptyHash(nil)

    // 3. Mid-flight profile switch returns .staleEpoch and does not hit profile B.
    transport.enableFileListGate()
    let switchTask = Task {
      await appState.fetchCandidateFilesForCollisionCheck(targets: [target])
    }
    await transport.waitUntilFileListInFlight(
      reaches: QBittorrentBackend.maxConcurrentFileListRequests
    )
    appState.selectProfile(profileB.id)
    transport.openFileListGate()
    let staleResult = await switchTask.value
    #expect(staleResult.status == .staleEpoch)
    #expect(staleResult.didFailClosed)
    #expect(transport.snapshot().hostsForFileLists.allSatisfy { $0 == "127.0.0.1:8080" })
  }

  @Test("Cancelling app/preferences after qBittorrent delta forces full sync on next poll")
  @MainActor
  func cancelPreferencesAfterQBitDeltaRecoversRate() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitCancelPrefs")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let prefsStarted = AsyncGate()
    let prefsGate = AsyncGate()
    let transport = ControllableQBitSyncTransport(
      onPreferences: { callIndex in
        if callIndex == 2 {
          await prefsStarted.open()
          await prefsGate.wait()
          try Task.checkCancellation()
        }
      }
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.sessionStats?.uploadSpeed == 1024)

    let cancelledRefresh = Task {
      await appState.refresh(forceSessionFetch: true, forceFullSync: false, isManual: false)
    }
    await prefsStarted.wait()
    cancelledRefresh.cancel()
    await prefsGate.open()
    await cancelledRefresh.value
    #expect(appState.sessionStats?.uploadSpeed == 1024)

    // Subsequent poll must send rid=0 and restore 2048 even though rid=2 delta would be empty.
    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.sessionStats?.uploadSpeed == 2048)
    #expect(appState.torrents.first?.rateUpload == 2048)
    #expect(transport.recordedRids() == [0, 1, 0])
  }

  @Test("Cancelling tracker hydration after qBittorrent delta forces full sync on next poll")
  @MainActor
  func cancelTrackerHydrationAfterQBitDeltaRecoversRate() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitCancelTrackers")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let trackerStarted = AsyncGate()
    let trackerGate = AsyncGate()
    let transport = ControllableQBitSyncTransport(
      triggerTrackerProbeOnDelta: true,
      onTrackers: {
        await trackerStarted.open()
        await trackerGate.wait()
        try Task.checkCancellation()
      }
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.sessionStats?.uploadSpeed == 1024)

    let cancelledRefresh = Task {
      await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    }
    await trackerStarted.wait()
    cancelledRefresh.cancel()
    await trackerGate.open()
    await cancelledRefresh.value
    #expect(appState.sessionStats?.uploadSpeed == 1024)

    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.sessionStats?.uploadSpeed == 2048)
    #expect(appState.torrents.first?.rateUpload == 2048)
    #expect(transport.recordedRids() == [0, 1, 0])
  }

  enum Supersession: CaseIterable, Sendable {
    case duringPreferences, duringSessionRead, switchProfile
  }

  @Test("Superseded qBittorrent refresh restores the rate", arguments: Supersession.allCases)
  @MainActor
  func supersededQBitRefreshRestoresRate(timing: Supersession) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "QBitSuperseded")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      id: UUID(),
      name: "qB",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let prefsStarted = AsyncGate()
    let prefsGate = AsyncGate()
    let transport = ControllableQBitSyncTransport(
      onPreferences: { callIndex in
        if callIndex == 2 {
          await prefsStarted.open()
          await prefsGate.wait()
        }
      }
    )
    let appState = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.addProfile(qbProfile, selectImmediately: true)

    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.sessionStats?.uploadSpeed == 1024)

    let supersededRefresh = Task {
      await appState.refresh(forceSessionFetch: true, forceFullSync: false, isManual: false)
    }
    await prefsStarted.wait()

    if timing == .duringSessionRead {
      // Finish the old refresh after supersession but before the new sync mode is chosen.
      appState.beforeRefreshSessionStateForTesting = {
        await prefsGate.open()
        await supersededRefresh.value
      }
    } else if timing == .switchProfile {
      let other = ServerProfile(
        id: UUID(), name: "Other", host: "127.0.0.1", port: 8081,
        rpcPath: "/api/v2", engine: .qbittorrent
      )
      appState.addProfile(other, selectImmediately: true)
    }

    await appState.refresh(forceSessionFetch: false, forceFullSync: false, isManual: false)
    #expect(appState.sessionStats?.uploadSpeed == 2048)
    #expect(appState.torrents.first?.rateUpload == 2048)
    #expect(transport.recordedRids() == [0, 1, 0])

    appState.beforeRefreshSessionStateForTesting = nil
    if timing == .switchProfile {
      await appState.refresh()
      #expect(transport.recordedRids() == [0, 1, 0, 3])
    }
    await prefsGate.open()
    await supersededRefresh.value
    #expect(appState.sessionStats?.uploadSpeed == 2048)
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

private final class ControllableQBitSyncTransport: RPCTransport, @unchecked Sendable {
  private static let torrentHash = String(repeating: "d", count: 40)
  private let lock = NSLock()
  private var rids: [Int] = []
  private var serverRid = 0
  private var currentUploadRate = 1024
  private var preferencesCalls = 0
  private let triggerTrackerProbeOnDelta: Bool
  private let onPreferences: (@Sendable (Int) async throws -> Void)?
  private let onTrackers: (@Sendable () async throws -> Void)?

  init(
    triggerTrackerProbeOnDelta: Bool = false,
    onPreferences: (@Sendable (Int) async throws -> Void)? = nil,
    onTrackers: (@Sendable () async throws -> Void)? = nil
  ) {
    self.triggerTrackerProbeOnDelta = triggerTrackerProbeOnDelta
    self.onPreferences = onPreferences
    self.onTrackers = onTrackers
  }

  func recordedRids() -> [Int] {
    lock.withLock { rids }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    guard
      let ok = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: [:]
      )
    else {
      preconditionFailure("Failed to construct HTTPURLResponse")
    }
    let path = url.path

    if path.hasSuffix("/app/preferences") {
      let callIndex = lock.withLock { () -> Int in
        preferencesCalls += 1
        return preferencesCalls
      }
      if let onPreferences {
        try await onPreferences(callIndex)
      }
      let json = #"{"save_path":"/downloads","dht":false,"pex":false,"lsd":false}"#
      return (Data(json.utf8), ok)
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), ok)
    }
    if path.hasSuffix("/app/version") {
      return (Data("v5.0.3".utf8), ok)
    }
    if path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), ok)
    }
    if path.hasSuffix("/torrents/trackers") {
      if let onTrackers {
        try await onTrackers()
      }
      return (Data("[]".utf8), ok)
    }
    if path.hasSuffix("/sync/maindata") {
      let queryRid =
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { $0.name == "rid" })?.value
        .flatMap(Int.init) ?? 0
      let (responseRid, rate) = lock.withLock { () -> (Int, Int) in
        rids.append(queryRid)
        serverRid += 1
        if serverRid == 2 {
          currentUploadRate = 2048
        }
        return (serverRid, currentUploadRate)
      }
      if queryRid == 0 {
        let json = """
          {
            "rid": \(responseRid),
            "full_update": true,
            "torrents": {
              "\(Self.torrentHash)": {
                "name": "Fixture",
                "state": "uploading",
                "progress": 1.0,
                "size": 4096,
                "total_size": 4096,
                "amount_left": 0,
                "dlspeed": 0,
                "upspeed": \(rate),
                "ratio": 1.0,
                "save_path": "/downloads",
                "added_on": 1700000000,
                "tracker": "https://pt.example.org/announce",
                "trackers_count": 1,
                "tags": ""
              }
            },
            "server_state": {
              "dl_info_speed": 0,
              "up_info_speed": \(rate),
              "free_space_on_disk": 500000
            }
          }
          """
        return (Data(json.utf8), ok)
      }
      if responseRid == 2 {
        let trackerField = triggerTrackerProbeOnDelta ? "" : "https://pt.example.org/announce"
        let json = """
          {
            "rid": 2,
            "torrents": {
              "\(Self.torrentHash)": {
                "upspeed": 2048,
                "tracker": "\(trackerField)",
                "trackers_count": 1
              }
            },
            "server_state": {
              "up_info_speed": 2048
            }
          }
          """
        return (Data(json.utf8), ok)
      }
      return (Data(#"{"rid":\#(responseRid)}"#.utf8), ok)
    }
    return (Data("Ok.".utf8), ok)
  }
}

private final class StubRSSFeedTransport: RSSHTTPTransport, @unchecked Sendable {
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let infoDict = Data("d4:name4:test12:piece lengthi16384e6:pieces20:01234567890123456789e".utf8)
    var torrentBytes = Data("d4:info".utf8)
    torrentBytes.append(infoDict)
    torrentBytes.append(Data("e".utf8))
    let response = HTTPURLResponse(
      url: url,
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    )
    guard let response else {
      throw URLError(.cannotParseResponse)
    }
    return (torrentBytes, response)
  }
}

private final class ConfigurableQBitWorkflowTransport: RPCTransport, @unchecked Sendable {
  static let sampleHash = String(repeating: "a", count: 40)
  static let secondHash = String(repeating: "b", count: 40)

  private let lock = NSLock()
  private var paths: [String] = []
  private var bodiesByPath: [(String, String)] = []
  private var ptSafe = true
  private var speedLimitsMode = "0"

  func setPTSafe(_ safe: Bool) {
    lock.withLock { ptSafe = safe }
  }

  func recordedPaths() -> [String] {
    lock.withLock { paths }
  }

  func recordedBodies(forSuffix suffix: String) -> [String] {
    lock.withLock {
      bodiesByPath.filter { $0.0.hasSuffix(suffix) }.map(\.1)
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    lock.withLock {
      paths.append(path)
      bodiesByPath.append((path, bodyString))
    }

    guard
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: path.hasSuffix("/auth/login")
          ? ["Set-Cookie": "SID=wf-sid; Path=/"] : nil
      )
    else {
      throw URLError(.cannotParseResponse)
    }

    if path.hasSuffix("/app/preferences") {
      let safe = lock.withLock { ptSafe }
      let val = safe ? "false" : "true"
      let json = """
        {
          "save_path":"/downloads","dht":\(val),"pex":\(val),"lsd":\(val),
          "alt_dl_limit":512000,"alt_up_limit":256000
        }
        """
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/transfer/toggleSpeedLimitsMode") {
      lock.withLock { speedLimitsMode = (speedLimitsMode == "0") ? "1" : "0" }
      return (Data("Ok.".utf8), okResponse)
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      let mode = lock.withLock { speedLimitsMode }
      return (Data(mode.utf8), okResponse)
    }
    if path.hasSuffix("/app/version") {
      return (Data("v5.0.3".utf8), okResponse)
    }
    if path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), okResponse)
    }
    if path.hasSuffix("/transfer/info") {
      let json = #"{"dl_info_speed":0,"up_info_speed":1024,"connection_status":"connected"}"#
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/torrents/trackers") {
      let json = #"[{"url":"https://pt.example.org/announce","status":2,"tier":0}]"#
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/torrents/properties") {
      let json = #"{"save_path":"/downloads","piece_size":16384,"pieces_num":4,"pieces_have":4}"#
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/torrents/files") {
      let json = #"[{"index":0,"name":"file.bin","size":4096,"progress":1.0,"priority":1}]"#
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/sync/torrentPeers") {
      return (Data(#"{"full_update":true,"peers":{}}"#.utf8), okResponse)
    }
    if path.hasSuffix("/torrents/pieceStates") {
      return (Data("[2,2,2,2]".utf8), okResponse)
    }
    if path.hasSuffix("/torrents/info") {
      let json = """
        [
          {
            "hash":"\(Self.sampleHash)",
            "name":"Protected Seed",
            "state":"uploading",
            "progress":1.0,
            "size":4096,
            "ratio":0.1,
            "seeding_time":60,
            "private":true,
            "tracker":"https://pt.example.org/announce"
          },
          {
            "hash":"\(Self.secondHash)",
            "name":"Safe Seed",
            "state":"uploading",
            "progress":1.0,
            "size":4096,
            "ratio":3.5,
            "seeding_time":999999,
            "tracker":"https://pt.example.org/announce"
          }
        ]
        """
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/sync/maindata") {
      let json = """
        {
          "rid":1,
          "full_update":true,
          "torrents":{
            "\(Self.sampleHash)":{
              "name":"Protected Seed",
              "state":"uploading",
              "progress":1.0,
              "size":4096,
              "total_size":4096,
              "amount_left":0,
              "dlspeed":0,
              "upspeed":512,
              "ratio":0.1,
              "seeding_time":60,
              "private":true,
              "save_path":"/downloads",
              "added_on":1700000000,
              "tracker":"https://pt.example.org/announce",
              "tags":""
            },
            "\(Self.secondHash)":{
              "name":"Safe Seed",
              "state":"uploading",
              "progress":1.0,
              "size":4096,
              "total_size":4096,
              "amount_left":0,
              "dlspeed":0,
              "upspeed":512,
              "ratio":3.5,
              "seeding_time":999999,
              "save_path":"/downloads",
              "added_on":1700000000,
              "tracker":"https://pt.example.org/announce",
              "tags":""
            }
          },
          "server_state":{"dl_info_speed":0,"up_info_speed":1024,"free_space_on_disk":500000}
        }
        """
      return (Data(json.utf8), okResponse)
    }
    return (Data("Ok.".utf8), okResponse)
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

private final class DelayedQBitCollisionAppTransport: RPCTransport, @unchecked Sendable {
  struct Snapshot: Sendable {
    let peakFileListConcurrency: Int
    let hostsForFileLists: [String]
  }

  private let hashes: [String]
  private let lock = NSLock()
  private var inFlightFileLists = 0
  private var peakFileListConcurrency = 0
  private var hostsForFileLists: [String] = []
  private var emptyHash: String?
  private var isGated = false
  private var gateWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var thresholdCount: Int?
  private var thresholdContinuation: CheckedContinuation<Void, Never>?

  init(hashes: [String]) {
    self.hashes = hashes
  }

  func setEmptyHash(_ hash: String?) {
    lock.withLock { emptyHash = hash }
  }

  func enableFileListGate() {
    lock.withLock { isGated = true }
  }

  func openFileListGate() {
    let waiters: [CheckedContinuation<Void, Error>] = lock.withLock {
      isGated = false
      let pending = Array(gateWaiters.values)
      gateWaiters.removeAll()
      return pending
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  func waitUntilFileListInFlight(reaches count: Int) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      lock.lock()
      if inFlightFileLists >= count {
        lock.unlock()
        continuation.resume()
        return
      }
      thresholdCount = count
      thresholdContinuation = continuation
      lock.unlock()
    }
  }

  func snapshot() -> Snapshot {
    lock.withLock {
      Snapshot(
        peakFileListConcurrency: peakFileListConcurrency,
        hostsForFileLists: hostsForFileLists
      )
    }
  }

  private func waitForGateIfNeeded() async throws {
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        if !isGated {
          lock.unlock()
          continuation.resume()
          return
        }
        if Task.isCancelled {
          lock.unlock()
          continuation.resume(throwing: CancellationError())
          return
        }
        gateWaiters[waiterID] = continuation
        lock.unlock()
      }
    } onCancel: {
      let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
        gateWaiters.removeValue(forKey: waiterID)
      }
      waiter?.resume(throwing: CancellationError())
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    guard
      let okResponse = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: path.hasSuffix("/auth/login")
          ? ["Set-Cookie": "SID=issue176-sid; Path=/"] : nil
      )
    else {
      throw URLError(.cannotParseResponse)
    }

    if path.hasSuffix("/auth/login") {
      return (Data("Ok.".utf8), okResponse)
    }
    if path.hasSuffix("/app/preferences") {
      let json = """
        {"save_path":"/downloads","dht":false,"pex":false,"lsd":false,
         "alt_dl_limit":0,"alt_up_limit":0}
        """
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), okResponse)
    }
    if path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), okResponse)
    }
    if path.hasSuffix("/app/version") {
      return (Data("v5.0.0".utf8), okResponse)
    }
    if path.hasSuffix("/sync/maindata") {
      let entries = hashes.enumerated().map { idx, hash in
        """
        "\(hash)":{
          "name":"Item-\(idx)",
          "state":"uploading",
          "progress":1.0,
          "size":4096,
          "total_size":4096,
          "amount_left":0,
          "dlspeed":0,
          "upspeed":0,
          "ratio":2.0,
          "seeding_time":86400,
          "private":true,
          "save_path":"/downloads",
          "added_on":1700000000,
          "tracker":"https://pt.example.org/announce",
          "tags":""
        }
        """
      }.joined(separator: ",")
      let json = """
        {
          "rid":1,
          "full_update":true,
          "torrents":{\(entries)},
          "server_state":{"dl_info_speed":0,"up_info_speed":0,"free_space_on_disk":500000}
        }
        """
      return (Data(json.utf8), okResponse)
    }
    if path.hasSuffix("/torrents/files") {
      let hostPort = "\(url.host ?? ""):\(url.port ?? 0)"
      let hash =
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == "hash" })?
        .value ?? ""

      let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
        inFlightFileLists += 1
        peakFileListConcurrency = max(peakFileListConcurrency, inFlightFileLists)
        hostsForFileLists.append(hostPort)
        if let target = thresholdCount, inFlightFileLists >= target {
          let pending = thresholdContinuation
          thresholdContinuation = nil
          thresholdCount = nil
          return pending
        }
        return nil
      }
      toResume?.resume()

      defer {
        lock.withLock { inFlightFileLists -= 1 }
      }

      try await waitForGateIfNeeded()
      try await Task.sleep(for: .milliseconds(10))
      if lock.withLock({ emptyHash }) == hash {
        return (Data("[]".utf8), okResponse)
      }
      // Share the same file path between hashes[0] and hashes[1] to exercise collision detection.
      let fileName =
        (hash == hashes[0] || hash == hashes[1]) ? "Shared/movie.mkv" : "Unique/\(hash).mkv"
      let json =
        #"[{"index":0,"name":"\#(fileName)","size":4096,"progress":1.0,"priority":1}]"#
      return (Data(json.utf8), okResponse)
    }
    return (Data("Ok.".utf8), okResponse)
  }
}
