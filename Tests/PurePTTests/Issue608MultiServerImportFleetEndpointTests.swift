import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue608MockTransport: RPCTransport {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
    let hadAuthHeader: Bool
    let downloadDir: String?
    let freeSpacePath: String?
  }

  struct MockTorrent: Sendable {
    let hash: String
    let name: String

    var json: [String: Any] {
      [
        "id": 1,
        "hashString": hash,
        "name": name,
        "status": 6,
        "totalSize": 1_048_576,
        "percentDone": 1.0,
        "rateDownload": 0,
        "rateUpload": 0,
        "eta": -1,
        "uploadRatio": 1.0,
        "error": 0,
        "errorString": "",
        "addedDate": 1_700_000_000,
        "downloadDir": "/downloads",
        "labels": [],
      ]
    }
  }

  private struct HostState {
    var reachable: Bool
    var sessionID: String
    var downloadDir: String
    var freeSpaceBytes: [String: Int64]
    var defaultFreeSpaceBytes: Int64
    var torrents: [MockTorrent]
    var isPTSafe: Bool
  }

  private var statesByHost: [String: HostState] = [:]
  private var recordedCalls: [RecordedCall] = []
  private var gatedTorrentGetHosts: Set<String> = []
  private var enteredTorrentGetHosts: Set<String> = []
  private var torrentGetEnteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var torrentGetReleaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]

  func configure(
    host: String,
    reachable: Bool = true,
    sessionID: String,
    downloadDir: String,
    defaultFreeSpaceBytes: Int64 = 100_000_000_000,
    freeSpaceBytes: [String: Int64] = [:],
    torrents: [MockTorrent] = [],
    isPTSafe: Bool = true
  ) {
    statesByHost[host] = HostState(
      reachable: reachable,
      sessionID: sessionID,
      downloadDir: downloadDir,
      freeSpaceBytes: freeSpaceBytes,
      defaultFreeSpaceBytes: defaultFreeSpaceBytes,
      torrents: torrents,
      isPTSafe: isPTSafe
    )
  }

  func setReachable(_ reachable: Bool, for host: String) {
    statesByHost[host]?.reachable = reachable
  }

  func resetCalls() {
    recordedCalls.removeAll()
  }

  func calls() -> [RecordedCall] {
    recordedCalls
  }

  func calls(for host: String) -> [RecordedCall] {
    recordedCalls.filter { $0.host == host }
  }

  func enableTorrentGetGate(for host: String) {
    gatedTorrentGetHosts.insert(host)
  }

  func waitForTorrentGetGateEntry(for host: String, timeoutSeconds: Double = 30.0) async -> Bool {
    if enteredTorrentGetHosts.contains(host) {
      return true
    }
    return await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitTorrentGetEntry(for: host)
        return true
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      if !result {
        self.cancelTorrentGetEntryWaiter(for: host)
      }
      return result
    }
  }

  private func awaitTorrentGetEntry(for host: String) async {
    if enteredTorrentGetHosts.contains(host) {
      return
    }
    await withCheckedContinuation { continuation in
      torrentGetEnteredWaiters[host] = continuation
    }
  }

  private func cancelTorrentGetEntryWaiter(for host: String) {
    if let waiter = torrentGetEnteredWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
  }

  func releaseTorrentGetGate(for host: String) {
    gatedTorrentGetHosts.remove(host)
    if let waiter = torrentGetReleaseWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
  }

  func releaseAllGates() {
    gatedTorrentGetHosts.removeAll()
    for waiter in torrentGetReleaseWaiters.values {
      waiter.resume()
    }
    torrentGetReleaseWaiters.removeAll()
    for waiter in torrentGetEnteredWaiters.values {
      waiter.resume()
    }
    torrentGetEnteredWaiters.removeAll()
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    var method = "unknown"
    var args: [String: Any] = [:]
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      if let rawMethod = json["method"] as? String {
        method = rawMethod
      }
      if let rawArgs = json["arguments"] as? [String: Any] {
        args = rawArgs
      }
    }
    let hadAuth = request.value(forHTTPHeaderField: "Authorization") != nil
    let downloadDir = args["download-dir"] as? String
    let freeSpacePath = args["path"] as? String
    recordedCalls.append(
      RecordedCall(
        host: host,
        method: method,
        hadAuthHeader: hadAuth,
        downloadDir: downloadDir,
        freeSpacePath: freeSpacePath
      )
    )

    if method == "torrent-get", gatedTorrentGetHosts.contains(host) {
      enteredTorrentGetHosts.insert(host)
      if let entered = torrentGetEnteredWaiters.removeValue(forKey: host) {
        entered.resume()
      }
      await withCheckedContinuation { continuation in
        torrentGetReleaseWaiters[host] = continuation
      }
    }

    guard let state = statesByHost[host], state.reachable else {
      throw URLError(.cannotConnectToHost)
    }
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["X-Transmission-Session-Id": state.sessionID]
      )
    else {
      throw URLError(.badServerResponse)
    }

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "dht-enabled": !state.isPTSafe,
          "pex-enabled": !state.isPTSafe,
          "lpd-enabled": !state.isPTSafe,
          "alt-speed-enabled": false,
          "alt-speed-down": 500,
          "alt-speed-up": 500,
          "download-dir": state.downloadDir,
          "rpc-version": 17,
          "version": "4.0.6",
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": state.torrents.count,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": state.torrents.count,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let path = freeSpacePath ?? state.downloadDir
      let size = state.freeSpaceBytes[path] ?? state.defaultFreeSpaceBytes
      payload = [
        "result": "success",
        "arguments": [
          "path": path,
          "size-bytes": size,
        ],
      ]
    case "torrent-get":
      payload = [
        "result": "success",
        "arguments": ["torrents": state.torrents.map(\.json)],
      ]
    case "torrent-add":
      let addedHash = String(repeating: "d", count: 40)
      payload = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 42,
            "name": "MultiServer Sample",
            "hashString": addedHash,
          ]
        ],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

@Suite("Issue #608 Multi-Server Import Fleet Endpoint Binding")
struct Issue608MultiServerImportFleetEndpointTests {
  private static let hostA = "server-a.lan"
  private static let lanHostB = "server-b.lan"
  private static let vpnHostB = "server-b.vpn"
  private static let sampleHash = String(repeating: "d", count: 40)

  private static func makeTorrentJSON(
    hash: String,
    name: String
  ) -> Issue608MockTransport.MockTorrent {
    Issue608MockTransport.MockTorrent(hash: hash, name: name)
  }

  private static func makeSampleSource() throws -> MultiServerImportSource {
    let uri = "magnet:?xt=urn:btih:\(sampleHash)&dn=MultiServerSample"
    return try #require(MultiServerImportSource.makeMagnet(uri: uri))
  }

  @MainActor
  private static func makeFailoverHarness(
    scope: String,
    allowStoredCredentials: Bool = true,
    extraProfiles: [ServerProfile] = []
  ) async throws -> (
    isolated: (defaults: UserDefaults, suiteName: String),
    transport: Issue608MockTransport,
    monitor: FleetMonitor,
    state: AppState,
    profileA: ServerProfile,
    profileB: ServerProfile,
    vpnAlt: ServerEndpoint
  ) {
    let isolated = try TestUserDefaults.makeIsolated(scope: scope)
    let transport = Issue608MockTransport()
    await transport.configure(
      host: hostA,
      sessionID: "session-a",
      downloadDir: "/downloads-a",
      defaultFreeSpaceBytes: 900_000_000_000
    )
    await transport.configure(
      host: lanHostB,
      sessionID: "session-b-real",
      downloadDir: "/lan-downloads",
      defaultFreeSpaceBytes: 111_000_000,
      torrents: [makeTorrentJSON(hash: String(repeating: "1", count: 40), name: "LAN Original")]
    )
    await transport.configure(
      host: vpnHostB,
      sessionID: "session-b-real",
      downloadDir: "/vpn-downloads",
      defaultFreeSpaceBytes: 500_000_000_000,
      freeSpaceBytes: ["/vpn-custom": 400_000_000_000],
      torrents: [makeTorrentJSON(hash: String(repeating: "1", count: 40), name: "VPN Real Seed")]
    )

    let vpnAlt = ServerEndpoint(
      id: UUID(uuidString: "60800000-0000-0000-0000-000000000002") ?? UUID(),
      label: "VPN",
      host: vpnHostB,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: allowStoredCredentials
    )
    let profileA = ServerProfile(
      id: UUID(uuidString: "60800000-0000-0000-0000-00000000000A") ?? UUID(),
      name: "Server A",
      host: hostA,
      port: 9091
    )
    let profileB = ServerProfile(
      id: UUID(uuidString: "60800000-0000-0000-0000-00000000000B") ?? UUID(),
      name: "Server B",
      host: lanHostB,
      port: 9091,
      username: "b-user",
      password: "b-secret",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    let allProfiles = [profileA, profileB] + extraProfiles
    let now = Date(timeIntervalSince1970: 1_700_000_608)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    await monitor.reconcile(
      profiles: allProfiles,
      selectedProfileID: profileA.id,
      isRunning: false
    )
    let state = AppState(
      profiles: allProfiles,
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetMonitor: monitor
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      version: "4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads-a",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()

    // Establish LAN baseline, then fail over B to VPN.
    let lanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
    )
    #expect(lanUpdate.activeEndpoint?.id == profileB.primaryEndpoint.id)
    state.applyBackgroundFleetSnapshotUpdateForTesting(lanUpdate)

    await transport.setReachable(false, for: lanHostB)
    let vpnUpdate = try #require(
      await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
    )
    #expect(vpnUpdate.activeEndpoint?.id == vpnAlt.id)
    state.applyBackgroundFleetSnapshotUpdateForTesting(vpnUpdate)

    // Re-enable LAN serving a completely different daemon.
    await transport.configure(
      host: lanHostB,
      reachable: true,
      sessionID: "session-rogue-lan",
      downloadDir: "/rogue-lan-downloads",
      defaultFreeSpaceBytes: 111,
      torrents: [makeTorrentJSON(hash: String(repeating: "f", count: 40), name: "Rogue LAN")],
      isPTSafe: true
    )
    await transport.resetCalls()
    return (isolated, transport, monitor, state, profileA, profileB, vpnAlt)
  }

  @MainActor
  private static func waitUntilDestinationProbeTaskCompletes(
    _ state: AppState,
    for serverID: UUID,
    timeoutSeconds: Double = 30.0
  ) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if state.fleetBridge.multiServerImportDestinationProbeTasks[serverID] == nil
        && !state.isMultiServerImportProbing
      {
        return true
      }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return state.fleetBridge.multiServerImportDestinationProbeTasks[serverID] == nil
      && !state.isMultiServerImportProbing
  }

  @MainActor
  @Test("Uses Fleet VPN endpoint for review probe, free-space probe, and execution")
  func usesVerifiedVPNEndpointEndToEnd() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-e2e")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let profileA = harness.profileA
      let profileB = harness.profileB
      let vpnAlt = harness.vpnAlt

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()

      let plan = try #require(state.multiServerImportPlan)
      let targetB = try #require(plan.targets.first(where: { $0.serverID == profileB.id }))
      #expect(targetB.displayAddress == vpnAlt.displayAddress)
      let expectedVPNKey = MultiServerImportCoordinator.canonicalEndpointDeduplicationKey(
        for: vpnAlt,
        engine: profileB.engine
      )
      #expect(targetB.endpointDedupKey == expectedVPNKey)
      #expect(targetB.targetPath == "/vpn-downloads")
      if case .known(let bytes, let path) = targetB.availableSpace {
        #expect(bytes == 500_000_000_000)
        #expect(path == "/vpn-downloads")
      } else {
        Issue.record("Expected known VPN free space from full probe")
      }
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      let probeVPNCalls = await transport.calls(for: Self.vpnHostB)
      #expect(probeVPNCalls.contains(where: { $0.method == "session-get" }))
      #expect(probeVPNCalls.contains(where: { $0.method == "free-space" }))

      // Destination free-space probe must also hit VPN and never touch LAN.
      await transport.resetCalls()
      state.setMultiServerImportDownloadDir("/vpn-custom", for: profileB.id)
      state.commitMultiServerImportDownloadDir(for: profileB.id, schedulePendingProbe: true)
      #expect(await Self.waitUntilDestinationProbeTaskCompletes(state, for: profileB.id))
      let updatedPlan = try #require(state.multiServerImportPlan)
      let updatedTargetB = try #require(
        updatedPlan.targets.first(where: { $0.serverID == profileB.id })
      )
      if case .known(let bytes, let path) = updatedTargetB.availableSpace {
        #expect(bytes == 400_000_000_000)
        #expect(path == "/vpn-custom")
      } else {
        Issue.record("Expected known VPN free space after destination edit")
      }
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      let destVPNCalls = await transport.calls(for: Self.vpnHostB)
      #expect(
        destVPNCalls.contains(where: {
          $0.method == "free-space" && $0.freeSpacePath == "/vpn-custom"
        })
      )

      // Execution must submit to VPN and send zero requests to LAN.
      await transport.resetCalls()
      let result = try #require(await state.executeMultiServerImportReview())
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == profileB.id })
      )
      #expect(outcomeB.status == .confirmed)
      #expect(outcomeB.displayAddress == vpnAlt.displayAddress)
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      let execVPNCalls = await transport.calls(for: Self.vpnHostB)
      #expect(
        execVPNCalls.contains(where: {
          $0.method == "torrent-add" && $0.downloadDir == "/vpn-custom"
        })
      )
    }
  }

  @MainActor
  @Test("Deduplication retains primary LAN alias and flags active VPN collision")
  func deduplicationUsesResolvedVPNAndPrimaryAlias() async throws {
    try await L10n.withLanguageMode(.english) {
      let lanAliasProfile = ServerProfile(
        id: UUID(uuidString: "60800000-0000-0000-0000-00000000000C") ?? UUID(),
        name: "Server C (LAN Alias)",
        host: Self.lanHostB,
        port: 9091
      )
      let vpnAliasProfile = ServerProfile(
        id: UUID(uuidString: "60800000-0000-0000-0000-00000000000D") ?? UUID(),
        name: "Server D (VPN Alias)",
        host: Self.vpnHostB,
        port: 9091
      )
      let harness = try await Self.makeFailoverHarness(
        scope: "issue608-dedup",
        extraProfiles: [lanAliasProfile, vpnAliasProfile]
      )
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [
          harness.profileA.id,
          harness.profileB.id,
          lanAliasProfile.id,
          vpnAliasProfile.id,
        ],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()

      let plan = try #require(state.multiServerImportPlan)
      let targetB = try #require(
        plan.targets.first(where: { $0.serverID == harness.profileB.id })
      )
      let targetC = try #require(
        plan.targets.first(where: { $0.serverID == lanAliasProfile.id })
      )
      let targetD = try #require(
        plan.targets.first(where: { $0.serverID == vpnAliasProfile.id })
      )
      #expect(targetB.displayAddress == harness.vpnAlt.displayAddress)
      #expect(targetC.disposition == .skippedDuplicateEndpoint)
      #expect(targetD.disposition == .skippedDuplicateEndpoint)
    }
  }

  @MainActor
  @Test("Strips stored credentials on VPN when allowStoredCredentials is false")
  func stripsCredentialsWhenDisallowedOnVPN() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(
        scope: "issue608-strip-creds",
        allowStoredCredentials: false
      )
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, harness.profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      let result = try #require(await state.executeMultiServerImportReview())
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == harness.profileB.id })
      )
      #expect(outcomeB.status == .confirmed)
      #expect(await harness.transport.calls(for: Self.lanHostB).isEmpty)
      let vpnCalls = await harness.transport.calls(for: Self.vpnHostB)
      #expect(!vpnCalls.isEmpty)
      #expect(vpnCalls.allSatisfy { !$0.hadAuthHeader })
    }
  }

  @MainActor
  @Test("Fails closed when live monitor generation drifts before submission")
  func failsClosedOnMonitorGenerationDriftBeforeSubmission() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-gen-drift")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let monitor = harness.monitor
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      await transport.resetCalls()

      // Advance monitor pollGeneration on the same VPN endpoint without applying to AppState yet.
      let initialMonitorGen =
        try #require(await monitor.activeEndpointBinding(for: profileB.id)).generation
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-b-real",
        downloadDir: "/lan-downloads",
        defaultFreeSpaceBytes: 111_000_000,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "1", count: 40), name: "LAN Original")
        ]
      )
      await monitor.reconcile(
        profiles: [harness.profileA],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      await monitor.reconcile(
        profiles: [harness.profileA, profileB],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      _ = try #require(await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true))
      await transport.setReachable(false, for: Self.lanHostB)
      let driftedUpdate = try #require(
        await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
      )
      #expect(driftedUpdate.activeEndpoint?.id == harness.vpnAlt.id)
      #expect(driftedUpdate.connectionGeneration > initialMonitorGen)
      // Re-enable rogue LAN daemon before attempting submission.
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-rogue-lan",
        downloadDir: "/rogue-lan-downloads",
        defaultFreeSpaceBytes: 111,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "f", count: 40), name: "Rogue LAN")
        ]
      )
      await transport.resetCalls()

      let result = try #require(await state.executeMultiServerImportReview())
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == profileB.id })
      )
      #expect(outcomeB.status == .failed)
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(
        await transport.calls(for: Self.vpnHostB).filter { $0.method == "torrent-add" }.isEmpty
      )
    }
  }

  @MainActor
  @Test("Fails closed when updated monitor generation is applied on same VPN endpoint")
  func failsClosedOnAppliedMonitorGenerationDrift() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-applied-gen-drift")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let monitor = harness.monitor
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      await transport.resetCalls()

      // Force a monitor generation bump on the same VPN endpoint and apply it to AppState.
      let initialMonitorGen =
        try #require(await monitor.activeEndpointBinding(for: profileB.id)).generation
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-b-real",
        downloadDir: "/lan-downloads",
        defaultFreeSpaceBytes: 111_000_000,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "1", count: 40), name: "LAN Original")
        ]
      )
      let resetProfile = ServerProfile(
        id: profileB.id,
        name: profileB.name,
        host: profileB.host,
        port: profileB.port,
        username: profileB.username,
        password: profileB.password,
        fleetMonitoringEnabled: false,
        alternativeEndpoints: profileB.alternativeEndpoints
      )
      await monitor.reconcile(
        profiles: [harness.profileA, resetProfile],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      await monitor.reconcile(
        profiles: [harness.profileA, profileB],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      _ = try #require(await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true))
      await transport.setReachable(false, for: Self.lanHostB)
      let bumpedUpdate = try #require(
        await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
      )
      #expect(bumpedUpdate.activeEndpoint?.id == harness.vpnAlt.id)
      #expect(bumpedUpdate.connectionGeneration > initialMonitorGen)
      state.applyBackgroundFleetSnapshotUpdateForTesting(bumpedUpdate)
      // Re-enable rogue LAN daemon before attempting submission.
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-rogue-lan",
        downloadDir: "/rogue-lan-downloads",
        defaultFreeSpaceBytes: 111,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "f", count: 40), name: "Rogue LAN")
        ]
      )
      await transport.resetCalls()

      let result = try #require(await state.executeMultiServerImportReview())
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == profileB.id })
      )
      #expect(outcomeB.status == .failed)
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(
        await transport.calls(for: Self.vpnHostB).filter { $0.method == "torrent-add" }.isEmpty
      )
    }
  }

  @MainActor
  @Test("Fails closed when VPN endpoint authorization is revoked before submission")
  func failsClosedWhenAuthorizationRevokedBeforeSubmission() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-revoked-auth")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      await transport.resetCalls()

      // Revoke approval on VPN endpoint without clearing stored Fleet snapshot.
      state.setAlternativeEndpointApproval(
        false,
        endpointID: harness.vpnAlt.id,
        for: profileB.id
      )
      #expect(
        state.profilesByID[profileB.id]?.alternativeEndpoints.first?.isApproved == false
      )

      let result = try #require(await state.executeMultiServerImportReview())
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == profileB.id })
      )
      #expect(outcomeB.status == .failed)
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(
        await transport.calls(for: Self.vpnHostB).filter { $0.method == "torrent-add" }.isEmpty
      )
    }
  }

  @MainActor
  @Test("Fails closed before add when monitor generation drifts during execution preflight")
  func failsClosedOnMidExecutionMonitorGenerationDrift() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-mid-exec-drift")
      let transport = harness.transport
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let monitor = harness.monitor
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      await transport.resetCalls()

      await transport.enableTorrentGetGate(for: Self.vpnHostB)
      let execTask = Task { @MainActor in
        await state.executeMultiServerImportReview()
      }
      let entered = await transport.waitForTorrentGetGateEntry(for: Self.vpnHostB)
      #expect(entered)

      // Drift monitor generation while execution is mid-preflight on VPN.
      await monitor.reconcile(
        profiles: [harness.profileA],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      await transport.releaseTorrentGetGate(for: Self.vpnHostB)

      let result = try #require(await execTask.value)
      let outcomeB = try #require(
        result.targetOutcomes.first(where: { $0.serverID == profileB.id })
      )
      #expect(outcomeB.status == .skipped || outcomeB.status == .failed)
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(
        await transport.calls(for: Self.vpnHostB).filter { $0.method == "torrent-add" }.isEmpty
      )
    }
  }

  @MainActor
  @Test("Destination free-space probe fails closed on unauthorized or drifted monitor binding")
  func destinationProbeFailsClosedOnMonitorDrift() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-dest-drift")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let monitor = harness.monitor
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      await transport.resetCalls()

      // Clear live monitor state before editing target path.
      await monitor.reconcile(
        profiles: [harness.profileA],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      state.setMultiServerImportDownloadDir("/vpn-other", for: profileB.id)
      state.commitMultiServerImportDownloadDir(for: profileB.id, schedulePendingProbe: true)
      #expect(await Self.waitUntilDestinationProbeTaskCompletes(state, for: profileB.id))

      let plan = try #require(state.multiServerImportPlan)
      let targetB = try #require(plan.targets.first(where: { $0.serverID == profileB.id }))
      if case .blocked = targetB.disposition {
        // Expected fail-closed state.
      } else {
        Issue.record(
          "Expected blocked disposition for drifted target B, got \(targetB.disposition)")
      }
      if case .unknown = targetB.availableSpace {
        // Expected cleared space.
      } else {
        Issue.record("Expected unknown availableSpace after monitor drift")
      }
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(await transport.calls(for: Self.vpnHostB).isEmpty)
    }
  }

  @MainActor
  @Test("Destination probe blocks target after applied connection generation bump")
  func destinationProbeBlocksAfterAppliedGenerationBump() async throws {
    try await L10n.withLanguageMode(.english) {
      let harness = try await Self.makeFailoverHarness(scope: "issue608-dest-applied-gen")
      defer {
        TestUserDefaults.cleanup(
          defaults: harness.isolated.defaults,
          suiteName: harness.isolated.suiteName
        )
      }
      let source = try Self.makeSampleSource()
      let state = harness.state
      let transport = harness.transport
      let monitor = harness.monitor
      let profileB = harness.profileB

      state.openMultiServerImportReview(
        source: source,
        initialServerIDs: [harness.profileA.id, profileB.id],
        initialPaused: true
      )
      await state.refreshMultiServerImportProbes()
      let initialPlan = try #require(state.multiServerImportPlan)
      let initialTargetB = try #require(
        initialPlan.targets.first(where: { $0.serverID == profileB.id })
      )
      #expect(initialTargetB.disposition == .ready)
      let initialMonitorGen =
        try #require(await monitor.activeEndpointBinding(for: profileB.id)).generation

      // Bump both monitorGeneration and fleetProfileGenerationByID on the same VPN endpoint.
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-b-real",
        downloadDir: "/lan-downloads",
        defaultFreeSpaceBytes: 111_000_000,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "1", count: 40), name: "LAN Original")
        ]
      )
      let resetProfile = ServerProfile(
        id: profileB.id,
        name: profileB.name,
        host: profileB.host,
        port: profileB.port,
        username: profileB.username,
        password: profileB.password,
        fleetMonitoringEnabled: false,
        alternativeEndpoints: profileB.alternativeEndpoints
      )
      await monitor.reconcile(
        profiles: [harness.profileA, resetProfile],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      await monitor.reconcile(
        profiles: [harness.profileA, profileB],
        selectedProfileID: harness.profileA.id,
        isRunning: false
      )
      _ = try #require(await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true))
      await transport.setReachable(false, for: Self.lanHostB)
      let bumpedUpdate = try #require(
        await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
      )
      #expect(bumpedUpdate.activeEndpoint?.id == harness.vpnAlt.id)
      #expect(bumpedUpdate.connectionGeneration > initialMonitorGen)
      state.applyBackgroundFleetSnapshotUpdateForTesting(bumpedUpdate)

      // Re-enable rogue LAN daemon and clear recorded calls before editing Target Path.
      await transport.configure(
        host: Self.lanHostB,
        reachable: true,
        sessionID: "session-rogue-lan",
        downloadDir: "/rogue-lan-downloads",
        defaultFreeSpaceBytes: 111,
        torrents: [
          Self.makeTorrentJSON(hash: String(repeating: "f", count: 40), name: "Rogue LAN")
        ]
      )
      await transport.resetCalls()

      state.setMultiServerImportDownloadDir("/vpn-other", for: profileB.id)
      state.commitMultiServerImportDownloadDir(for: profileB.id, schedulePendingProbe: true)
      #expect(await Self.waitUntilDestinationProbeTaskCompletes(state, for: profileB.id))

      let updatedPlan = try #require(state.multiServerImportPlan)
      let updatedTargetB = try #require(
        updatedPlan.targets.first(where: { $0.serverID == profileB.id })
      )
      if case .blocked = updatedTargetB.disposition {
        // Expected fail-closed state after applied connectionGeneration bump.
      } else {
        let disposition = updatedTargetB.disposition
        Issue.record("Expected blocked disposition after generation bump, got \(disposition)")
      }
      if case .unknown = updatedTargetB.availableSpace {
        // Expected cleared space.
      } else {
        Issue.record("Expected unknown availableSpace after applied generation bump")
      }
      #expect(await transport.calls(for: Self.lanHostB).isEmpty)
      #expect(await transport.calls(for: Self.vpnHostB).isEmpty)
    }
  }
}
