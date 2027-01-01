import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue619MockTransport: RPCTransport {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
    let hadAuthHeader: Bool
    let arguments: [String: String]
  }

  private struct HostState {
    var reachable: Bool
    var sessionID: String
    var version: String
    var dhtEnabled: Bool
    var pexEnabled: Bool
    var lpdEnabled: Bool
    var torrents: [[String: Any]]
  }

  private var statesByHost: [String: HostState] = [:]
  private var recordedCalls: [RecordedCall] = []

  func configure(
    host: String,
    reachable: Bool = true,
    sessionID: String,
    version: String = "4.0.6",
    isPTSafe: Bool = true,
    torrents: [[String: Any]] = []
  ) {
    statesByHost[host] = HostState(
      reachable: reachable,
      sessionID: sessionID,
      version: version,
      dhtEnabled: !isPTSafe,
      pexEnabled: !isPTSafe,
      lpdEnabled: !isPTSafe,
      torrents: torrents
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

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    var method = "unknown"
    var parsedArgs: [String: Any] = [:]
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      if let rawMethod = json["method"] as? String {
        method = rawMethod
      }
      if let args = json["arguments"] as? [String: Any] {
        parsedArgs = args
      }
    }
    let stringArgs = parsedArgs.compactMapValues { value -> String? in
      if let boolValue = value as? Bool { return boolValue ? "true" : "false" }
      if let stringValue = value as? String { return stringValue }
      return nil
    }
    let hadAuth = request.value(forHTTPHeaderField: "Authorization") != nil
    recordedCalls.append(
      RecordedCall(host: host, method: method, hadAuthHeader: hadAuth, arguments: stringArgs)
    )

    guard var state = statesByHost[host], state.reachable else {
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
          "dht-enabled": state.dhtEnabled,
          "pex-enabled": state.pexEnabled,
          "lpd-enabled": state.lpdEnabled,
          "alt-speed-enabled": false,
          "alt-speed-down": 500,
          "alt-speed-up": 500,
          "download-dir": "/downloads",
          "rpc-version": 17,
          "version": state.version,
        ],
      ]
    case "session-set":
      if let dht = parsedArgs["dht-enabled"] as? Bool { state.dhtEnabled = dht }
      if let pex = parsedArgs["pex-enabled"] as? Bool { state.pexEnabled = pex }
      if let lpd = parsedArgs["lpd-enabled"] as? Bool { state.lpdEnabled = lpd }
      statesByHost[host] = state
      payload = ["result": "success", "arguments": [String: Any]()]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": state.torrents.count,
          "downloadSpeed": 0,
          "uploadSpeed": 100,
          "pausedTorrentCount": 0,
          "torrentCount": state.torrents.count,
        ],
      ]
    case "torrent-get":
      payload = [
        "result": "success",
        "arguments": [
          "torrents": state.torrents
        ],
      ]
    default:
      payload = ["result": "success", "arguments": [String: Any]()]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    return (data, response)
  }
}

@Suite("Issue #619 Verified Fleet Endpoint Handoff")
struct Issue619FleetEndpointHandoffTests {
  private static let targetHash = String(repeating: "a", count: 40)
  private static let otherHash = String(repeating: "b", count: 40)
  private static let activeHost = "active-a.example.test"
  private static let lanHost = "lan-b.example.test"
  private static let vpnHost = "vpn-b.example.test"
  private static let waitTimeoutSeconds: Double = 30

  private static func makeTorrentJSON(hash: String, name: String) -> [String: Any] {
    [
      "id": 1,
      "hashString": hash,
      "name": name,
      "status": 6,
      "percentDone": 1.0,
      "totalSize": 4096,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 100,
      "uploadRatio": 2.0,
      "uploadedEver": 8192,
      "downloadedEver": 4096,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1_700_000_000,
      "secondsSeeding": 500_000,
      "isPrivate": true,
      "trackerStats": [
        [
          "id": 0,
          "announce": "https://tracker.example/announce",
          "host": "tracker.example",
          "lastAnnounceResult": "Success",
          "lastAnnounceSucceeded": true,
          "lastAnnounceTime": 1_700_000_000,
          "seederCount": 5,
          "leecherCount": 1,
          "downloadCount": 10,
        ]
      ],
    ]
  }

  private static func makeVPNAlternative(
    id: UUID = UUID(),
    host: String = vpnHost,
    useHTTPS: Bool = false,
    isApproved: Bool = true,
    isEnabled: Bool = true,
    allowStoredCredentials: Bool = false
  ) -> ServerEndpoint {
    ServerEndpoint(
      id: id,
      label: "VPN",
      host: host,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: useHTTPS,
      isApproved: isApproved,
      isEnabled: isEnabled,
      allowStoredCredentials: allowStoredCredentials
    )
  }

  @MainActor
  private static func waitUntil(
    timeoutSeconds: Double = waitTimeoutSeconds,
    _ condition: @MainActor () -> Bool
  ) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if condition() {
        return true
      }
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
  }

  @MainActor
  private static func makeFailoverFixture(
    scope: String,
    vpnIsPTSafe: Bool = false,
    lanIsPTSafe: Bool = false,
    selectedInitially: UUID? = nil,
    useHTTPSPrimary: Bool = false,
    vpnUseHTTPS: Bool = false
  ) async throws -> (
    defaults: UserDefaults,
    suiteName: String,
    transport: Issue619MockTransport,
    monitor: FleetMonitor,
    state: AppState,
    profileA: ServerProfile,
    profileB: ServerProfile,
    vpnAlt: ServerEndpoint,
    now: Date
  ) {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: scope)
    let transport = Issue619MockTransport()
    await transport.configure(
      host: activeHost,
      sessionID: "session-a",
      isPTSafe: true,
      torrents: [makeTorrentJSON(hash: otherHash, name: "Active Torrent")]
    )
    await transport.configure(
      host: lanHost,
      sessionID: "session-b-real",
      isPTSafe: lanIsPTSafe,
      torrents: [makeTorrentJSON(hash: targetHash, name: "VPN Release")]
    )
    await transport.configure(
      host: vpnHost,
      sessionID: "session-b-real",
      isPTSafe: vpnIsPTSafe,
      torrents: [makeTorrentJSON(hash: targetHash, name: "VPN Release")]
    )

    let vpnAlt = makeVPNAlternative(useHTTPS: vpnUseHTTPS, allowStoredCredentials: false)
    let profileA = ServerProfile(name: "A", host: activeHost, port: 9091)
    let profileB = ServerProfile(
      name: "B",
      host: lanHost,
      port: 9091,
      useHTTPS: useHTTPSPrimary,
      username: "b-user",
      password: "b-secret",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 5.0)
    let startSelected = selectedInitially ?? profileA.id
    await monitor.reconcile(
      profiles: [profileA, profileB],
      selectedProfileID: startSelected,
      isRunning: false
    )
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: startSelected,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      fleetMonitor: monitor
    )
    state.ptSafeModeEnabled = true
    state.setMainWindowOpen(true)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    return (defaults, suiteName, transport, monitor, state, profileA, profileB, vpnAlt, now)
  }

  private static func buildVPNRow(
    state: AppState,
    monitor: FleetMonitor,
    transport: Issue619MockTransport,
    profileB: ServerProfile,
    vpnAlt: ServerEndpoint,
    now: Date
  ) async throws -> (FleetSnapshotUpdate, FleetBrowserRow) {
    // Establish baseline identity on LAN, then fail over to VPN.
    let lanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
    )
    #expect(lanUpdate.activeEndpoint?.id == profileB.primaryEndpoint.id)
    await state.applyBackgroundFleetSnapshotUpdateForTesting(lanUpdate)

    await transport.setReachable(false, for: lanHost)
    let vpnUpdate = try #require(
      await monitor.pollProfileUpdateOnce(profileB, forceSessionFetch: true)
    )
    #expect(vpnUpdate.activeEndpoint?.id == vpnAlt.id)
    await state.applyBackgroundFleetSnapshotUpdateForTesting(vpnUpdate)

    // Bring LAN back up serving a different, unsafe daemon.
    await transport.configure(
      host: lanHost,
      reachable: true,
      sessionID: "session-rogue-lan",
      version: "3.0.0",
      isPTSafe: false,
      torrents: [makeTorrentJSON(hash: otherHash, name: "Rogue LAN Release")]
    )
    await transport.resetCalls()

    let input = await MainActor.run { state.makeFleetBrowserBuildInput(now: now) }
    let built = try #require(AppState.buildFleetBrowserDataset(from: input))
    let row = try #require(built.dataset.rows.first { $0.serverID == profileB.id })
    return (vpnUpdate, row)
  }

  @Test(
    "openFleetBrowserRow carries VPN endpoint on Inspect and Return with zero LAN requests",
    arguments: [true, false]
  )
  @MainActor
  func openFleetBrowserRowCarriesVerifiedVPNEndpoint(openInspector: Bool) async throws {
    let fixture = try await Self.makeFailoverFixture(
      scope: "issue619.handoff.\(openInspector)",
      vpnIsPTSafe: false,
      lanIsPTSafe: true
    )
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: openInspector)

    let handoffDone = await Self.waitUntil {
      fixture.state.fleetBridge.fleetRowOpenTask == nil
        && fixture.state.selectedProfileID == fixture.profileB.id
    }
    #expect(handoffDone)
    await fixture.state.profileSwitchTask?.value

    let switched = await Self.waitUntil {
      fixture.state.selectedProfileID == fixture.profileB.id
        && fixture.state.hasCompletedFullTorrentSync
        && fixture.state.pendingJumpTarget == nil
    }
    #expect(switched)

    #expect(fixture.state.selectedProfile.activeEndpointID == fixture.vpnAlt.id)
    #expect(fixture.state.selectedProfile.activeEndpoint.id == fixture.vpnAlt.id)
    #expect(fixture.state.selectedTorrentIDs == [TorrentID(Self.targetHash)])
    #expect(fixture.state.isInspectorPresented == openInspector)

    // Zero requests (neither polls nor PT Safe Mode writes) may reach the LAN daemon.
    let lanCalls = await fixture.transport.calls(for: Self.lanHost)
    #expect(lanCalls.isEmpty)

    // VPN must receive the first poll, the PT Safe Mode session-set write, and zero leaked auth.
    let vpnCalls = await fixture.transport.calls(for: Self.vpnHost)
    #expect(vpnCalls.contains { $0.method == "torrent-get" })
    #expect(vpnCalls.contains { $0.method == "session-get" })
    #expect(vpnCalls.contains { $0.method == "session-set" })
    #expect(vpnCalls.allSatisfy { !$0.hadAuthHeader })
  }

  @Test("Revisiting B on VPN after prior LAN visit does not spuriously bump generation")
  @MainActor
  func revisitingServerOnFailoverEndpointPreservesJump() async throws {
    let fixture = try await Self.makeFailoverFixture(
      scope: "issue619.revisit",
      vpnIsPTSafe: true,
      lanIsPTSafe: true,
      selectedInitially: nil
    )
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    // Visit B first while it is on LAN, then switch away to A.
    fixture.state.selectProfile(fixture.profileB.id)
    let switchedAway = await Self.waitUntil {
      fixture.state.selectedProfileID == fixture.profileB.id
        && fixture.state.fleetBridge.fleetActiveBindingTokenByID[fixture.profileB.id] != nil
    }
    #expect(switchedAway)
    fixture.state.selectProfile(fixture.profileA.id)
    await fixture.monitor.reconcile(
      profiles: fixture.state.profiles,
      selectedProfileID: fixture.profileA.id,
      isRunning: false
    )

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    let handoffDone = await Self.waitUntil {
      fixture.state.fleetBridge.fleetRowOpenTask == nil
        && fixture.state.selectedProfileID == fixture.profileB.id
    }
    #expect(handoffDone)
    await fixture.state.profileSwitchTask?.value

    let completed = await Self.waitUntil {
      fixture.state.selectedProfileID == fixture.profileB.id
        && fixture.state.hasCompletedFullTorrentSync
        && fixture.state.pendingJumpTarget == nil
    }
    #expect(completed)
    #expect(fixture.state.selectedProfile.activeEndpointID == fixture.vpnAlt.id)
    #expect(fixture.state.selectedTorrentIDs == [TorrentID(Self.targetHash)])
    #expect(fixture.state.isInspectorPresented)
    #expect(await fixture.transport.calls(for: Self.lanHost).isEmpty)
  }

  @Test("openFleetBrowserRow fails closed when live monitor generation or endpoint drifts")
  @MainActor
  func failsClosedOnLiveMonitorDrift() async throws {
    let fixture = try await Self.makeFailoverFixture(scope: "issue619.drift")
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    // Drift FleetMonitor back to LAN without applying the new snapshot to AppState.
    await fixture.transport.configure(
      host: Self.lanHost,
      reachable: true,
      sessionID: "session-b-real",
      isPTSafe: false,
      torrents: [Self.makeTorrentJSON(hash: Self.targetHash, name: "VPN Release")]
    )
    await fixture.transport.setReachable(false, for: Self.vpnHost)
    _ = await fixture.monitor.pollProfileUpdateOnce(fixture.profileB, forceSessionFetch: true)
    await fixture.transport.resetCalls()

    L10n.withLanguageMode(.english) {
      fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    }

    let finished = await Self.waitUntil {
      fixture.state.fleetBridge.fleetRowOpenTask == nil && fixture.state.actionNotice != nil
    }
    #expect(finished)
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.selectedProfile.id == fixture.profileA.id)
    #expect(fixture.state.profiles.first { $0.id == fixture.profileB.id }?.activeEndpointID == nil)
    #expect(fixture.state.actionNotice?.style == .info)
    #expect(await fixture.transport.calls(for: Self.lanHost).isEmpty)
    #expect(await fixture.transport.calls(for: Self.vpnHost).isEmpty)
  }

  @Test("openFleetBrowserRow fails closed when monitor drops binding before handoff")
  @MainActor
  func failsClosedOnMissingMonitorBinding() async throws {
    let fixture = try await Self.makeFailoverFixture(scope: "issue619.missing")
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    // Drop B from the monitor before opening the row.
    await fixture.monitor.reconcile(
      profiles: [fixture.profileA],
      selectedProfileID: fixture.profileA.id,
      isRunning: false
    )
    await fixture.transport.resetCalls()

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: false)
    let finished = await Self.waitUntil {
      fixture.state.fleetBridge.fleetRowOpenTask == nil && fixture.state.actionNotice != nil
    }
    #expect(finished)
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.actionNotice?.style == .info)
    #expect(await fixture.transport.calls().isEmpty)
  }

  @Test("openFleetBrowserRow fails closed when endpoint approval is revoked before handoff")
  @MainActor
  func failsClosedOnRevokedAuthorization() async throws {
    let fixture = try await Self.makeFailoverFixture(scope: "issue619.revoked")
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    // Revoke VPN approval before opening the row.
    fixture.state.setAlternativeEndpointApproval(
      false,
      endpointID: fixture.vpnAlt.id,
      for: fixture.profileB.id
    )
    await fixture.transport.resetCalls()

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.actionNotice?.style == .info)
    #expect(await fixture.transport.calls().isEmpty)
  }

  @Test("openFleetBrowserRow fails closed on HTTPS downgrade attempt")
  @MainActor
  func failsClosedOnHTTPSDowngrade() async throws {
    let fixture = try await Self.makeFailoverFixture(
      scope: "issue619.downgrade",
      useHTTPSPrimary: true,
      vpnUseHTTPS: false
    )
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    // Inject an unauthorized HTTP endpoint state directly to simulate downgrade drift.
    let gen = fixture.state.fleetConnectionGeneration(for: fixture.profileB.id)
    fixture.state.fleetBridge.backgroundFleetActiveEndpoints[fixture.profileB.id] = fixture.vpnAlt
    fixture.state.fleetBridge.backgroundFleetMonitorGenerations[fixture.profileB.id] = 1
    let row = FleetBrowserRow(
      id: FleetRowID(
        serverID: fixture.profileB.id,
        connectionGeneration: gen,
        torrentID: TorrentID(Self.targetHash)
      ),
      serverID: fixture.profileB.id,
      serverName: fixture.profileB.name,
      serverEngine: fixture.profileB.engine,
      serverAvailability: .live,
      connectionToken: fixture.profileB.profile(
        using: fixture.vpnAlt,
        includeStoredCredentials: false
      ).fleetConnectionToken,
      connectionGeneration: gen,
      summary: FleetTorrentSummary(
        id: TorrentID(Self.targetHash),
        name: "Downgraded",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1024,
        rateDownload: 0,
        rateUpload: 0,
        hasError: false
      ),
      hitAndRunState: .unknown,
      sameHashServerCount: 1
    )

    fixture.state.openFleetBrowserRow(row, openInspector: true)
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.actionNotice?.style == .info)
    #expect(await fixture.transport.calls().isEmpty)
  }

  @Test("Cancelling navigation supersedes an in-flight monitored row open")
  @MainActor
  func supersededNavigationCancelsPendingRowOpen() async throws {
    let fixture = try await Self.makeFailoverFixture(scope: "issue619.cancel")
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    #expect(fixture.state.fleetBridge.fleetRowOpenTask != nil)

    fixture.state.openFleetOverview(tab: .overview)
    #expect(fixture.state.fleetBridge.fleetRowOpenTask == nil)
    #expect(fixture.state.isFleetOverviewActive)

    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.isFleetOverviewActive)
    #expect(await fixture.transport.calls(for: Self.lanHost).isEmpty)
    #expect(await fixture.transport.calls(for: Self.vpnHost).isEmpty)
  }

  @Test("updateProfile clears unauthorized activeEndpointID and resets selected connection")
  @MainActor
  func updateProfileMaintainsSelectedEndpointAuthorization() async throws {
    let fixture = try await Self.makeFailoverFixture(
      scope: "issue619.update",
      vpnIsPTSafe: true,
      lanIsPTSafe: true
    )
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: false)
    let handoffDone = await Self.waitUntil {
      fixture.state.fleetBridge.fleetRowOpenTask == nil
        && fixture.state.selectedProfileID == fixture.profileB.id
    }
    #expect(handoffDone)
    await fixture.state.profileSwitchTask?.value

    let switched = await Self.waitUntil {
      fixture.state.selectedProfileID == fixture.profileB.id
        && fixture.state.hasCompletedFullTorrentSync
    }
    #expect(switched)
    #expect(fixture.state.selectedProfile.activeEndpointID == fixture.vpnAlt.id)

    // Disable the active VPN endpoint through updateProfile and verify activeEndpointID clears
    // and the selected client resets back to the primary LAN endpoint.
    var edited = fixture.state.selectedProfile
    edited.alternativeEndpoints[0].isEnabled = false
    _ = fixture.state.updateProfile(edited)

    let persisted = try #require(
      fixture.state.profiles.first { $0.id == fixture.profileB.id }
    )
    #expect(persisted.activeEndpointID == nil)
    #expect(persisted.activeEndpoint.id == fixture.profileB.primaryEndpoint.id)
    await fixture.state.profileSwitchTask?.value
    let resetDone = await fixture.state.client.profileSnapshot
    #expect(resetDone.profile.host == Self.lanHost)
  }

  @Test("updateProfile changing activeEndpointID on non-selected profile invalidates fleet state")
  @MainActor
  func updateProfileNonSelectedActiveEndpointInvalidatesBackgroundState() async throws {
    let fixture = try await Self.makeFailoverFixture(
      scope: "issue619.update.bg",
      vpnIsPTSafe: true,
      lanIsPTSafe: true
    )
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )
    #expect(fixture.state.fleetBridge.backgroundFleetActiveEndpoints[fixture.profileB.id] != nil)
    #expect(fixture.state.fleetBridge.backgroundFleetMonitorGenerations[fixture.profileB.id] != nil)
    #expect(fixture.state.backgroundFleetSnapshots[fixture.profileB.id] != nil)

    // Switch activeEndpointID on non-selected profile B without editing primary or alternatives.
    var edited = try #require(
      fixture.state.profiles.first { $0.id == fixture.profileB.id }
    )
    edited.activeEndpointID = fixture.vpnAlt.id
    let stampBefore = fixture.state.currentFleetUpdateStamp(for: fixture.profileB.id)
    _ = fixture.state.updateProfile(edited)

    #expect(fixture.state.fleetBridge.backgroundFleetActiveEndpoints[fixture.profileB.id] == nil)
    #expect(fixture.state.fleetBridge.backgroundFleetMonitorGenerations[fixture.profileB.id] == nil)
    #expect(fixture.state.backgroundFleetSnapshots[fixture.profileB.id] == nil)
    #expect(fixture.state.pendingFleetResetProfileIDs.contains(fixture.profileB.id))
    #expect(fixture.state.currentFleetUpdateStamp(for: fixture.profileB.id) != stampBefore)

    // Reverting activeEndpointID back to primary (nil) must reject the stale VPN row.
    edited.activeEndpointID = nil
    _ = fixture.state.updateProfile(edited)
    await fixture.transport.resetCalls()
    fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(fixture.state.actionNotice?.style == .info)
    #expect(await fixture.transport.calls().isEmpty)
  }

  @Test("selectSidebarFilter cancels an in-flight monitored row open")
  @MainActor
  func selectSidebarFilterCancelsPendingRowOpen() async throws {
    let fixture = try await Self.makeFailoverFixture(scope: "issue619.sidebar.cancel")
    defer { TestUserDefaults.cleanup(defaults: fixture.defaults, suiteName: fixture.suiteName) }

    let (_, vpnRow) = try await Self.buildVPNRow(
      state: fixture.state,
      monitor: fixture.monitor,
      transport: fixture.transport,
      profileB: fixture.profileB,
      vpnAlt: fixture.vpnAlt,
      now: fixture.now
    )

    fixture.state.openFleetBrowserRow(vpnRow, openInspector: true)
    #expect(fixture.state.fleetBridge.fleetRowOpenTask != nil)

    fixture.state.selectSidebarFilter(.status(.errors))
    #expect(fixture.state.fleetBridge.fleetRowOpenTask == nil)
    #expect(!fixture.state.isFleetOverviewActive)
    #expect(fixture.state.sidebarFilter == .status(.errors))

    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.state.selectedProfileID == fixture.profileA.id)
    #expect(await fixture.transport.calls(for: Self.lanHost).isEmpty)
    #expect(await fixture.transport.calls(for: Self.vpnHost).isEmpty)
  }
}
