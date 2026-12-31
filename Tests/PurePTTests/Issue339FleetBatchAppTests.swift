import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor BatchAppMockTransport: RPCTransport {
  struct Call: Sendable {
    let host: String
    let method: String
    let ids: [String]
  }

  private(set) var calls: [Call] = []
  private var torrentsByHost: [String: [[String: Any]]] = [:]
  private var sessionByHost: [String: [String: Any]] = [:]

  func configure(host: String, torrents: [[String: Any]], session: [String: Any]? = nil) {
    torrentsByHost[host] = torrents
    sessionByHost[host] =
      session ?? [
        "dht-enabled": false,
        "pex-enabled": false,
        "lpd-enabled": false,
        "alt-speed-enabled": false,
        "alt-speed-down": 500,
        "alt-speed-up": 500,
        "download-dir": "/downloads",
        "rpc-version": 17,
        "version": "4.0.0",
      ]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? "unknown"
    let args = bodyDict["arguments"] as? [String: Any] ?? [:]
    let rawIDs = (args["ids"] as? [Any])?.map { "\($0)" } ?? []
    calls.append(Call(host: host, method: method, ids: rawIDs))

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = ["result": "success", "arguments": sessionByHost[host] ?? [:]]
    case "torrent-get":
      payload = ["result": "success", "arguments": ["torrents": torrentsByHost[host] ?? []]]
    case "torrent-stop", "torrent-start", "torrent-verify", "torrent-reannounce":
      payload = ["result": "success", "arguments": [:]]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "mock-sid"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }

  func mutationCalls() -> [Call] {
    calls.filter {
      $0.method != "torrent-get" && $0.method != "session-get" && $0.method != "session-stats"
    }
  }

  func removeCalls() -> [Call] {
    calls.filter { $0.method.contains("remove") || $0.method.contains("delete") }
  }
}

@Suite("Issue #339 Cross-Server Batch Actions App Integration")
struct Issue339FleetBatchAppTests {
  private static let sharedHash = String(repeating: "a", count: 40)
  private static let secondHash = String(repeating: "b", count: 40)

  private static func transmissionTorrentJSON(
    id: Int,
    hash: String,
    name: String,
    trackerHost: String,
    secondsSeeding: Int64,
    uploadRatio: Double,
    status: Int = 6
  ) -> [String: Any] {
    [
      "id": id,
      "hashString": hash,
      "name": name,
      "status": status,
      "percentDone": 1.0,
      "totalSize": 1024,
      "leftUntilDone": 0,
      "rateDownload": 0,
      "rateUpload": 0,
      "uploadRatio": uploadRatio,
      "uploadedEver": 200,
      "downloadedEver": 1024,
      "eta": -1,
      "error": 0,
      "errorString": "",
      "downloadDir": "/downloads",
      "addedDate": 1_700_000_000,
      "secondsSeeding": secondsSeeding,
      "isPrivate": true,
      "trackerStats": [
        [
          "id": 0,
          "announce": "https://\(trackerHost)/announce",
          "host": trackerHost,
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

  private static func makeRow(
    profile: ServerProfile,
    generation: UInt64,
    hash: String,
    name: String,
    availability: FleetServerAvailability = .live,
    hitAndRunState: FleetHitAndRunState = .notApplicable
  ) -> FleetBrowserRow {
    let tid = TorrentID(hash)
    return FleetBrowserRow(
      id: FleetRowID(serverID: profile.id, connectionGeneration: generation, torrentID: tid),
      serverID: profile.id,
      serverName: profile.name,
      serverEngine: profile.engine,
      serverAvailability: availability,
      connectionToken: profile.fleetConnectionToken,
      connectionGeneration: generation,
      summary: FleetTorrentSummary(
        id: tid,
        name: name,
        status: .seed,
        percentDone: 1.0,
        totalSize: 1024,
        rateDownload: 0,
        rateUpload: 0,
        hasError: false
      ),
      hitAndRunState: hitAndRunState,
      sameHashServerCount: 2
    )
  }

  @Test("AppState preview freezes selection, never switches active profile, and sends zero removes")
  @MainActor
  func appStateFrozenPreviewAndNoProfileSwitch() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue339.app")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = BatchAppMockTransport()
    await transport.configure(
      host: "10.0.0.1",
      torrents: [
        Self.transmissionTorrentJSON(
          id: 1,
          hash: Self.sharedHash,
          name: "Shared",
          trackerHost: "hr.tracker.example",
          secondsSeeding: 60,
          uploadRatio: 0.1
        )
      ]
    )
    await transport.configure(
      host: "10.0.0.2",
      torrents: [
        Self.transmissionTorrentJSON(
          id: 1,
          hash: Self.sharedHash,
          name: "Shared",
          trackerHost: "free.tracker.example",
          secondsSeeding: 500_000,
          uploadRatio: 3.0
        )
      ]
    )

    let serverA = ServerProfile(name: "ActiveA", host: "10.0.0.1", port: 9091)
    let serverB = ServerProfile(
      name: "RemoteB", host: "10.0.0.2", port: 9091, fleetMonitoringEnabled: true)
    let serverC = ServerProfile(
      name: "OfflineC", host: "10.0.0.3", port: 9091, fleetMonitoringEnabled: true)

    let logStore = InMemoryBatchOperationLogStore()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [serverA, serverB, serverC],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: logStore,
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 0, targetRatio: nil, conditionMode: .either),
      privateTorrentsOnly: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "hr.tracker.example",
          rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0, conditionMode: .either)
        )
      ]
    )
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    state.backgroundFleetSnapshots[serverB.id] = FleetServerSnapshot(
      id: serverB.id,
      profileName: serverB.name,
      displayAddress: serverB.displayAddress,
      engine: serverB.engine,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: now,
      connectionGeneration: state.fleetConnectionGeneration(for: serverB.id),
      torrentSummaries: []
    )
    state.backgroundFleetSnapshots[serverC.id] = FleetServerSnapshot(
      id: serverC.id,
      profileName: serverC.name,
      displayAddress: serverC.displayAddress,
      engine: serverC.engine,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .error,
      isConnected: false,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: nil,
      unsafeProtocols: [],
      lastErrorMessage: "Connection refused",
      lastUpdatedAt: now,
      connectionGeneration: state.fleetConnectionGeneration(for: serverC.id),
      torrentSummaries: []
    )

    // Empty selection must return nil and trigger zero RPCs.
    let emptyPreview = await state.prepareFleetBatchPreview(action: .pause, rows: [])
    #expect(emptyPreview == nil)
    #expect(!state.isFleetBatchSheetPresented)

    var selectedRows = [
      Self.makeRow(
        profile: serverA,
        generation: state.fleetConnectionGeneration(for: serverA.id),
        hash: Self.sharedHash,
        name: "Shared",
        hitAndRunState: .protected
      ),
      Self.makeRow(
        profile: serverB,
        generation: state.fleetConnectionGeneration(for: serverB.id),
        hash: Self.sharedHash,
        name: "Shared",
        hitAndRunState: .notApplicable
      ),
      Self.makeRow(
        profile: serverC,
        generation: state.fleetConnectionGeneration(for: serverC.id),
        hash: Self.secondHash,
        name: "OfflineTask",
        availability: .disconnected
      ),
    ]

    let preview = await state.prepareFleetBatchPreview(action: .pause, rows: selectedRows)
    #expect(preview != nil)
    #expect(state.isFleetBatchSheetPresented)
    #expect(state.isAnyModalSheetPresented)

    // Mutate caller's selection AFTER preview — execution must still use frozen selection.
    selectedRows.removeAll()

    let result = await state.applyActiveFleetBatch()
    #expect(result != nil)
    #expect(state.selectedProfileID == serverA.id)

    let mutations = await transport.mutationCalls()
    #expect(mutations.count == 1)
    #expect(mutations.first?.host == "10.0.0.2")
    #expect(mutations.first?.method == "torrent-stop")
    // TransmissionRPCClient maps canonical infohash to the daemon's numeric wire ID.
    #expect(mutations.first?.ids == ["1"])
    #expect(await transport.removeCalls().isEmpty)

    // #338 records persisted for all 3 servers sharing parentBatchID.
    #expect(state.batchOperationRecords.count == 3)
    let parentIDs = Set(state.batchOperationRecords.compactMap(\.parentBatchID))
    #expect(parentIDs == Set([result?.parentBatchID].compactMap { $0 }))
    let recA = state.batchOperationRecords.first { $0.serverID == serverA.id }
    let recB = state.batchOperationRecords.first { $0.serverID == serverB.id }
    let recC = state.batchOperationRecords.first { $0.serverID == serverC.id }
    #expect(recA?.items.first?.status == .skipped)
    #expect(recA?.items.first?.failureCategory == .hitAndRunProtected)
    #expect(recB?.items.first?.status == .confirmed)
    #expect(recC?.items.first?.status == .failed)
    #expect(recC?.items.first?.failureCategory == .serverUnavailable)
  }

  @Test("restoreSafetyHold and credential failures block preview and execution on all profiles")
  @MainActor
  func ineligibleProfilesBlocked() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue339.ineligible")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = BatchAppMockTransport()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let serverA = ServerProfile(name: "HeldActive", host: "10.0.0.61", port: 9091)
    let serverB = ServerProfile(
      name: "CredFailRemote", host: "10.0.0.62", port: 9091, fleetMonitoringEnabled: true)

    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    state.backgroundFleetSnapshots[serverB.id] = FleetServerSnapshot(
      id: serverB.id,
      profileName: serverB.name,
      displayAddress: serverB.displayAddress,
      engine: serverB.engine,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .healthy,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: true,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: now,
      connectionGeneration: state.fleetConnectionGeneration(for: serverB.id),
      torrentSummaries: []
    )

    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [serverA.id])
    state.serverCredentialFailures[serverB.id] = KeychainAccessFailure(
      kind: .locked,
      status: nil,
      redactedMessage: "Keychain unavailable"
    )

    let rows = [
      Self.makeRow(
        profile: serverA,
        generation: state.fleetConnectionGeneration(for: serverA.id),
        hash: Self.sharedHash,
        name: "HeldTask"
      ),
      Self.makeRow(
        profile: serverB,
        generation: state.fleetConnectionGeneration(for: serverB.id),
        hash: Self.secondHash,
        name: "CredFailTask"
      ),
    ]
    let preview = await state.prepareFleetBatchPreview(
      action: .verify,
      rows: rows,
      presentSheet: false
    )
    #expect(preview?.totalEligibleCount == 0)
    #expect(preview?.totalSkippedCount == 2)
    for group in preview?.serverGroups ?? [] {
      #expect(group.serverSkipReason == .serverDisconnected)
    }
    #expect(await transport.calls.isEmpty)
  }

  @Test("Sheet handoff defers presentation via PendingMainWindowSheet and window close resets")
  @MainActor
  func sheetHandoffAndWindowCloseReset() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue339.sheet")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let serverA = ServerProfile(name: "ActiveA", host: "10.0.0.71", port: 9091)
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.setMainWindowOpen(true)

    let rows = [
      Self.makeRow(
        profile: serverA,
        generation: state.fleetConnectionGeneration(for: serverA.id),
        hash: Self.sharedHash,
        name: "TaskA"
      )
    ]
    _ = await state.prepareFleetBatchPreview(action: .verify, rows: rows, presentSheet: true)
    #expect(state.isFleetBatchSheetPresented)

    state.openOperationHistoryFromFleetBatch()
    #expect(!state.isFleetBatchSheetPresented)
    #expect(!state.isBatchHistorySheetPresented)
    #expect(state.pendingMainWindowSheet == .batchHistory)

    state.handleModalSheetDismissed()
    #expect(state.isBatchHistorySheetPresented)
    #expect(state.pendingMainWindowSheet == nil)

    // Closing the main window with Operation History presented clears isBatchHistorySheetPresented
    // so a queued Add Torrent request flushes on reopen without manually resetting the flag.
    let queuedMagnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
    state.openAddTorrentSheet(magnetURL: queuedMagnet)
    #expect(!state.isAddTorrentSheetPresented)
    #expect(state.queuedAddTorrentCount == 1)

    state.setMainWindowOpen(false)
    #expect(!state.isBatchHistorySheetPresented)
    #expect(!state.isAnyModalSheetPresented)

    state.setMainWindowOpen(true)
    #expect(state.isAddTorrentSheetPresented)
    #expect(state.pendingMagnetURL == queuedMagnet)
    #expect(state.queuedAddTorrentCount == 0)
    state.isAddTorrentSheetPresented = false
    state.handleAddTorrentSheetDismissed()
    #expect(!state.isAnyModalSheetPresented)

    // Window close clears isFleetBatchSheetPresented so isAnyModalSheetPresented cannot stick.
    state.isFleetBatchSheetPresented = true
    state.setMainWindowOpen(false)
    #expect(!state.isFleetBatchSheetPresented)
    #expect(!state.isAnyModalSheetPresented)
  }
}

private actor BatchFailoverMockTransport: RPCTransport {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
    let hadAuthHeader: Bool
  }

  private var reachableHosts: Set<String> = []
  private var torrentsDataByHost: [String: Data] = [:]
  private var sessionDataByHost: [String: Data] = [:]
  private var recordedCalls: [RecordedCall] = []
  private var gateHost: String?
  private var gateMethod: String?
  private var gateEnteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var gateReleaseWaiters: [CheckedContinuation<Void, Never>] = []
  private var gateEntered = false
  private var gateReleased = false

  func installGate(host: String, method: String) {
    gateHost = host
    gateMethod = method
    gateEntered = false
    gateReleased = false
  }

  func waitForGateEntry() async {
    if gateEntered { return }
    await withCheckedContinuation { continuation in
      gateEnteredWaiters.append(continuation)
    }
  }

  func releaseGate() {
    gateReleased = true
    let waiters = gateReleaseWaiters
    gateReleaseWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }

  func configure(
    host: String,
    reachable: Bool,
    torrentsData: Data,
    sessionData: Data
  ) {
    if reachable {
      reachableHosts.insert(host)
    } else {
      reachableHosts.remove(host)
    }
    torrentsDataByHost[host] = torrentsData
    sessionDataByHost[host] = sessionData
  }

  func setReachable(_ reachable: Bool, for host: String) {
    if reachable {
      reachableHosts.insert(host)
    } else {
      reachableHosts.remove(host)
    }
  }

  func resetCalls() {
    recordedCalls.removeAll()
  }

  func calls(for host: String? = nil) -> [RecordedCall] {
    guard let host else { return recordedCalls }
    return recordedCalls.filter { $0.host == host }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? "unknown"
    let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
    recordedCalls.append(
      RecordedCall(host: host, method: method, hadAuthHeader: !authHeader.isEmpty)
    )

    if gateHost == host, gateMethod == method, !gateReleased {
      gateEntered = true
      let entered = gateEnteredWaiters
      gateEnteredWaiters.removeAll()
      for waiter in entered {
        waiter.resume()
      }
      await withCheckedContinuation { continuation in
        gateReleaseWaiters.append(continuation)
      }
    }

    guard reachableHosts.contains(host) else {
      throw URLError(.cannotConnectToHost)
    }

    let payloadData: Data
    switch method {
    case "session-get":
      payloadData = sessionDataByHost[host] ?? Data()
    case "session-stats":
      payloadData =
        try JSONSerialization.data(
          withJSONObject: [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 1,
              "pausedTorrentCount": 0,
              "torrentCount": 1,
              "downloadSpeed": 0,
              "uploadSpeed": 100,
              "cumulative-stats": [
                "uploadedBytes": 100,
                "downloadedBytes": 100,
                "filesAdded": 1,
                "sessionCount": 1,
                "secondsActive": 60,
              ],
              "current-stats": [
                "uploadedBytes": 100,
                "downloadedBytes": 100,
                "filesAdded": 1,
                "sessionCount": 1,
                "secondsActive": 60,
              ],
            ],
          ]
        )
    case "torrent-get":
      payloadData = torrentsDataByHost[host] ?? Data()
    case "torrent-stop", "torrent-start", "torrent-verify", "torrent-reannounce":
      payloadData =
        try JSONSerialization.data(
          withJSONObject: ["result": "success", "arguments": [String: String]()]
        )
    default:
      payloadData =
        try JSONSerialization.data(
          withJSONObject: ["result": "success", "arguments": [String: String]()]
        )
    }

    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "sid-\(host)"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (payloadData, response)
  }
}

@Suite("Issue #515 Fleet Batch Active Endpoint Failover")
struct Issue515FleetBatchFailoverTests {
  private static let sharedHash = String(repeating: "c", count: 40)

  private static func sessionData(version: String = "4.0.6") throws -> Data {
    try JSONSerialization.data(
      withJSONObject: [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
          "alt-speed-down": 500,
          "alt-speed-up": 500,
          "download-dir": "/downloads",
          "rpc-version": 17,
          "version": version,
        ],
      ]
    )
  }

  private static func torrentsData(
    hash: String,
    name: String,
    status: Int = 6
  ) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: [
        "result": "success",
        "arguments": [
          "torrents": [
            [
              "id": 1,
              "hashString": hash,
              "name": name,
              "status": status,
              "percentDone": 1.0,
              "totalSize": 1024,
              "leftUntilDone": 0,
              "rateDownload": 0,
              "rateUpload": 0,
              "uploadRatio": 2.0,
              "uploadedEver": 2048,
              "downloadedEver": 1024,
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
          ]
        ],
      ]
    )
  }

  private static func makeSafeSession() -> SessionConfig {
    SessionConfig(
      version: "4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: false,
      altSpeedDown: 500,
      altSpeedUp: 500
    )
  }

  private static func makeSeedTorrent(hash: String, name: String) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 2048,
      downloadedEver: 1024,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      isPrivate: true
    )
  }

  @Test("Selected server failover binds batch pause to VPN with zero requests to old LAN host")
  @MainActor
  func selectedFailoverTargetsVPNAndInvalidatesOldPreview() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.selected")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-selected.example.local"
    let vpnHost = "100.64.5.10"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let torrentsPayload = try Self.torrentsData(hash: Self.sharedHash, name: "SharedMovie")
    await transport.configure(
      host: lanHost,
      reachable: true,
      torrentsData: torrentsPayload,
      sessionData: sessionPayload
    )
    await transport.configure(
      host: vpnHost,
      reachable: false,
      torrentsData: torrentsPayload,
      sessionData: sessionPayload
    )

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      username: "alice",
      password: "secret",
      alternativeEndpoints: [vpnAlt]
    )
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.endpointFailoverSleepHandler = { _ in }
    state.setMainWindowOpen(true)
    state.connectionState = .connected
    state.sessionConfig = Self.makeSafeSession()
    state.lastSuccessfulRefreshAt = now
    state.torrents = [Self.makeSeedTorrent(hash: Self.sharedHash, name: "SharedMovie")]
    state.serverIdentitiesByProfileID[profile.id] = ServerIdentitySnapshot(
      engine: .transmission,
      daemonVersion: "4.0.6",
      downloadDir: "/downloads",
      torrentCount: 1,
      sampleInfoHashes: [Self.sharedHash]
    )
    state.syncFleetTelemetryCaches()

    let lanInput = state.makeFleetBrowserBuildInput(now: now)
    let lanBuilt = try #require(AppState.buildFleetBrowserDataset(from: lanInput))
    let lanRow = try #require(lanBuilt.dataset.rows.first)

    let lanPreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: true
    )
    #expect(lanPreview?.totalEligibleCount == 1)
    #expect(state.activeFleetBatchPreview != nil)
    #expect(state.isFleetBatchSheetPresented)

    // Drop LAN and bring VPN online serving the same hash.
    await transport.setReachable(false, for: lanHost)
    await transport.setReachable(true, for: vpnHost)

    let failoverOutcome = await state.runActiveServerFailover(
      from: state.selectedProfile,
      currentEndpoint: state.selectedProfile.activeEndpoint,
      epoch: state.connectionEpoch,
      refreshGen: state.refreshGeneration
    )
    #expect(failoverOutcome == .switched)
    #expect(state.selectedProfile.activeEndpointID == vpnAlt.id)

    // Wait for switchSelectedProfileEndpoint task to finish connecting and refreshing on VPN.
    await state.profileSwitchTask?.value
    #expect(state.connectionState.isConnected)
    #expect(state.sessionConfig != nil)

    // Old LAN preview must be invalidated immediately.
    #expect(state.activeFleetBatchPreview == nil)
    #expect(!state.isFleetBatchSheetPresented)

    // Restore LAN serving the exact same hash to prove batch never touches the old host.
    await transport.setReachable(true, for: lanHost)
    await transport.resetCalls()

    // Re-previewing the stale LAN row must skip with serverConnectionChanged and zero batch RPCs.
    let stalePreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: false
    )
    #expect(stalePreview?.totalEligibleCount == 0)
    #expect(stalePreview?.serverGroups.first?.serverSkipReason == .serverConnectionChanged)
    // Ignore the unrelated background port-test reachability probe triggered on connect to VPN.
    let staleBatchCalls = await transport.calls().filter { $0.method != "port-test" }
    #expect(staleBatchCalls.isEmpty)
    #expect(await transport.calls(for: lanHost).isEmpty)

    // Build a fresh row after failover and execute pause.
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()
    let vpnInput = state.makeFleetBrowserBuildInput(now: now)
    let vpnBuilt = try #require(AppState.buildFleetBrowserDataset(from: vpnInput))
    let vpnRow = try #require(vpnBuilt.dataset.rows.first)
    #expect(vpnRow.connectionGeneration > lanRow.connectionGeneration)
    #expect(vpnRow.connectionToken != lanRow.connectionToken)

    let vpnPreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [vpnRow],
      presentSheet: false
    )
    #expect(vpnPreview?.totalEligibleCount == 1)

    let result = await state.applyActiveFleetBatch()
    #expect(result?.totalCounts.confirmed == 1)
    #expect(await transport.calls(for: lanHost).isEmpty)
    let vpnMethods = await transport.calls(for: vpnHost).map(\.method)
    #expect(vpnMethods.contains("torrent-get"))
    #expect(vpnMethods.contains("torrent-stop"))
  }

  @Test("Selected server with mismatched activeClient fails closed with zero requests to old host")
  @MainActor
  func selectedMismatchedActiveClientFailsClosed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue515.selected.mismatch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-mismatch.example.local"
    let vpnHost = "100.64.5.11"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let torrentsPayload = try Self.torrentsData(hash: Self.sharedHash, name: "SharedMovie")
    await transport.configure(
      host: lanHost, reachable: true, torrentsData: torrentsPayload, sessionData: sessionPayload)
    await transport.configure(
      host: vpnHost, reachable: true, torrentsData: torrentsPayload, sessionData: sessionPayload)

    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    // Intentionally point state.client at LAN while profile targets VPN.
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    let lanProfile = profile.profile(using: profile.primaryEndpoint, includeStoredCredentials: true)
    state.client = TorrentBackendFactory.makeBackend(profile: lanProfile, transport: transport)
    state.connectionState = .connected
    state.sessionConfig = Self.makeSafeSession()
    state.lastSuccessfulRefreshAt = now
    state.torrents = [Self.makeSeedTorrent(hash: Self.sharedHash, name: "SharedMovie")]
    state.syncFleetTelemetryCaches()

    let input = state.makeFleetBrowserBuildInput(now: now)
    let built = try #require(AppState.buildFleetBrowserDataset(from: input))
    let row = try #require(built.dataset.rows.first)
    let preview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [row],
      presentSheet: false
    )
    #expect(preview?.totalEligibleCount == 1)

    let result = await state.applyActiveFleetBatch()
    #expect(result?.totalCounts.confirmed == 0)
    #expect(result?.totalCounts.skipped == 1)
    #expect(result?.serverResults.first?.outcomes.first?.skipReason == .serverConnectionChanged)
    #expect(await transport.calls(for: lanHost).isEmpty)
    #expect(await transport.calls(for: vpnHost).isEmpty)
  }

  @Test("Background failover binds batch pause and resume to VPN without leaking credentials")
  @MainActor
  func backgroundFailoverTargetsVPNWithoutOldHostOrCredentials() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.background")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let activeHost = "active-ctrl.example.local"
    let lanHost = "lan-bg.example.local"
    let vpnHost = "100.64.5.20"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let seedTorrents = try Self.torrentsData(hash: Self.sharedHash, name: "SharedBG", status: 6)
    await transport.configure(
      host: activeHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: lanHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: vpnHost, reachable: false, torrentsData: seedTorrents, sessionData: sessionPayload)

    let activeProfile = ServerProfile(name: "Active", host: activeHost, port: 9091)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: false
    )
    let bgProfile = ServerProfile(
      name: "RemoteBG",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      username: "bguser",
      password: "bgsecret",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 3.0)
    await monitor.reconcile(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      isRunning: false
    )
    let state = AppState(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      fleetMonitor: monitor
    )
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.setMainWindowOpen(true)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()

    let lanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    #expect(lanUpdate.activeEndpoint?.id == bgProfile.primaryEndpoint.id)
    state.applyBackgroundFleetSnapshotUpdateForTesting(lanUpdate)

    let lanInput = state.makeFleetBrowserBuildInput(now: now)
    let lanBuilt = try #require(AppState.buildFleetBrowserDataset(from: lanInput))
    let lanRow = try #require(lanBuilt.dataset.rows.first { $0.serverID == bgProfile.id })

    let lanPreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: true
    )
    #expect(lanPreview?.totalEligibleCount == 1)
    #expect(state.isFleetBatchSheetPresented)

    // Fail background server over from LAN to cross-origin VPN.
    await transport.setReachable(false, for: lanHost)
    await transport.setReachable(true, for: vpnHost)
    let vpnUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    #expect(vpnUpdate.activeEndpoint?.id == vpnAlt.id)
    #expect(vpnUpdate.connectionGeneration > lanUpdate.connectionGeneration)
    state.applyBackgroundFleetSnapshotUpdateForTesting(vpnUpdate)

    // Old LAN preview must be invalidated immediately.
    #expect(state.activeFleetBatchPreview == nil)
    #expect(!state.isFleetBatchSheetPresented)

    // Restore LAN serving the exact same hash to ensure zero batch requests go to LAN.
    await transport.setReachable(true, for: lanHost)
    await transport.resetCalls()

    let stalePreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: false
    )
    #expect(stalePreview?.totalEligibleCount == 0)
    #expect(stalePreview?.serverGroups.first?.serverSkipReason == .serverConnectionChanged)
    #expect(await transport.calls().isEmpty)

    // Build a fresh VPN row and pause.
    let vpnInput = state.makeFleetBrowserBuildInput(now: now)
    let vpnBuilt = try #require(AppState.buildFleetBrowserDataset(from: vpnInput))
    let vpnRow = try #require(vpnBuilt.dataset.rows.first { $0.serverID == bgProfile.id })
    #expect(vpnRow.connectionGeneration > lanRow.connectionGeneration)
    #expect(vpnRow.connectionToken != lanRow.connectionToken)

    let vpnPausePreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [vpnRow],
      presentSheet: false
    )
    #expect(vpnPausePreview?.totalEligibleCount == 1)
    let pauseResult = await state.applyActiveFleetBatch()
    #expect(pauseResult?.totalCounts.confirmed == 1)

    #expect(await transport.calls(for: lanHost).isEmpty)
    let vpnPauseCalls = await transport.calls(for: vpnHost)
    #expect(vpnPauseCalls.contains { $0.method == "torrent-get" })
    #expect(vpnPauseCalls.contains { $0.method == "torrent-stop" })
    #expect(vpnPauseCalls.allSatisfy { !$0.hadAuthHeader })

    // Exercise resume (PT Safe Mode session-get + torrent-start) after failover too.
    let pausedTorrents = try Self.torrentsData(hash: Self.sharedHash, name: "SharedBG", status: 0)
    await transport.configure(
      host: vpnHost, reachable: true, torrentsData: pausedTorrents, sessionData: sessionPayload)
    await transport.resetCalls()
    let resumeRow = FleetBrowserRow(
      id: vpnRow.id,
      serverID: vpnRow.serverID,
      serverName: vpnRow.serverName,
      serverEngine: vpnRow.serverEngine,
      serverAvailability: .live,
      connectionToken: vpnRow.connectionToken,
      connectionGeneration: vpnRow.connectionGeneration,
      summary: FleetTorrentSummary(
        id: vpnRow.summary.id,
        name: vpnRow.summary.name,
        status: .stopped,
        percentDone: 1.0,
        totalSize: 1024,
        rateDownload: 0,
        rateUpload: 0,
        hasError: false
      ),
      hitAndRunState: .notApplicable,
      sameHashServerCount: 1
    )
    let resumePreview = await state.prepareFleetBatchPreview(
      action: .resume,
      rows: [resumeRow],
      presentSheet: false
    )
    #expect(resumePreview?.totalEligibleCount == 1)
    let resumeResult = await state.applyActiveFleetBatch()
    #expect(resumeResult?.totalCounts.confirmed == 1)
    #expect(await transport.calls(for: lanHost).isEmpty)
    let vpnResumeCalls = await transport.calls(for: vpnHost)
    #expect(vpnResumeCalls.contains { $0.method == "session-get" })
    #expect(vpnResumeCalls.contains { $0.method == "torrent-start" })
    #expect(vpnResumeCalls.allSatisfy { !$0.hadAuthHeader })
  }

  @Test("Background batch fails closed when FleetMonitor has already moved endpoints")
  @MainActor
  func backgroundMonitorDriftFailsClosed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.bg.drift")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let activeHost = "active-drift.example.local"
    let lanHost = "lan-drift.example.local"
    let vpnHost = "100.64.5.21"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let seedTorrents = try Self.torrentsData(hash: Self.sharedHash, name: "SharedDrift", status: 6)
    await transport.configure(
      host: activeHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: lanHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: vpnHost, reachable: false, torrentsData: seedTorrents, sessionData: sessionPayload)

    let activeProfile = ServerProfile(name: "Active", host: activeHost, port: 9091)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let bgProfile = ServerProfile(
      name: "RemoteDrift",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 3.0)
    await monitor.reconcile(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      isRunning: false
    )
    let state = AppState(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      fleetMonitor: monitor
    )
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()

    let lanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(lanUpdate)

    let lanInput = state.makeFleetBrowserBuildInput(now: now)
    let lanBuilt = try #require(AppState.buildFleetBrowserDataset(from: lanInput))
    let lanRow = try #require(lanBuilt.dataset.rows.first { $0.serverID == bgProfile.id })
    let lanPreview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: false
    )
    #expect(lanPreview?.totalEligibleCount == 1)

    // Move FleetMonitor to VPN without applying the update to AppState yet.
    await transport.setReachable(false, for: lanHost)
    await transport.setReachable(true, for: vpnHost)
    let vpnUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    #expect(vpnUpdate.activeEndpoint?.id == vpnAlt.id)

    await transport.setReachable(true, for: lanHost)
    await transport.resetCalls()

    let result = await state.applyActiveFleetBatch()
    #expect(result?.totalCounts.confirmed == 0)
    #expect(result?.totalCounts.skipped == 1)
    #expect(result?.serverResults.first?.outcomes.first?.skipReason == .serverConnectionChanged)
    #expect(await transport.calls(for: lanHost).isEmpty)
    #expect(await transport.calls(for: vpnHost).isEmpty)
  }

  @Test("Invalidating preview during retry reconciliation never leaks isFleetBatchReconciling")
  @MainActor
  func invalidationDuringRetryReconcileClearsFlag() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.reconcile.flag")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let hostA = "reconcile-a.example.local"
    let hostB = "reconcile-b.example.local"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let seedTorrents = try Self.torrentsData(hash: Self.sharedHash, name: "RetryItem", status: 6)
    await transport.configure(
      host: hostA, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: hostB, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.installGate(host: hostA, method: "torrent-get")

    let profileA = ServerProfile(name: "A", host: hostA, port: 9091)
    let profileB = ServerProfile(
      name: "B", host: hostB, port: 9091, fleetMonitoringEnabled: true)
    let logStore = InMemoryBatchOperationLogStore()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: logStore,
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()

    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profileA.id,
      serverEngine: .transmission,
      serverConnectionToken: profileA.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .failed,
          failureCategory: .network,
          updatedAt: now
        )
      ]
    )
    try logStore.recordIntent(record, now: now)
    state.reloadBatchOperationHistory()

    let retryTask = Task { @MainActor in
      await state.prepareFleetBatchRetryPreview(for: [record.id], presentSheet: false)
    }

    await transport.waitForGateEntry()
    #expect(state.isFleetBatchReconciling)

    // Invalidate binding on an unrelated server while reconciliation is suspended.
    state.invalidateFleetBatchPreviewIfNeeded(for: profileB.id)
    await transport.releaseGate()
    _ = await retryTask.value

    #expect(!state.isFleetBatchReconciling)
    #expect(state.activeFleetBatchPreview == nil)
  }

  @Test("Background resolveServer fails closed when monitor drops state or rotates generation")
  @MainActor
  func backgroundMonitorMissingOrRotatedGenerationFailsClosed() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.bg.stopped")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let activeHost = "active-stop.example.local"
    let lanHost = "lan-stop.example.local"
    let vpnHost = "100.64.5.30"
    let transport = BatchFailoverMockTransport()
    let sessionPayload = try Self.sessionData()
    let seedTorrents = try Self.torrentsData(hash: Self.sharedHash, name: "SharedStop", status: 6)
    await transport.configure(
      host: activeHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: lanHost, reachable: true, torrentsData: seedTorrents, sessionData: sessionPayload)
    await transport.configure(
      host: vpnHost, reachable: false, torrentsData: seedTorrents, sessionData: sessionPayload)

    let activeProfile = ServerProfile(name: "Active", host: activeHost, port: 9091)
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let bgProfile = ServerProfile(
      name: "RemoteStop",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [vpnAlt]
    )

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let monitor = FleetMonitor(transport: transport, requestTimeout: 3.0)
    await monitor.reconcile(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      isRunning: false
    )
    let state = AppState(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
      fleetMonitor: monitor
    )
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now
    state.syncFleetTelemetryCaches()

    let lanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(lanUpdate)
    let lanInput = state.makeFleetBrowserBuildInput(now: now)
    let lanBuilt = try #require(AppState.buildFleetBrowserDataset(from: lanInput))
    let lanRow = try #require(lanBuilt.dataset.rows.first { $0.serverID == bgProfile.id })
    let preview = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [lanRow],
      presentSheet: false
    )
    #expect(preview?.totalEligibleCount == 1)

    // Case 1: FleetMonitor stops (drops state) while AppState still has a monitorGeneration > 0.
    await monitor.stopAll()
    await transport.resetCalls()
    let stoppedResult = await state.applyActiveFleetBatch()
    #expect(stoppedResult?.totalCounts.confirmed == 0)
    #expect(stoppedResult?.totalCounts.skipped == 1)
    #expect(
      stoppedResult?.serverResults.first?.outcomes.first?.skipReason == .serverConnectionChanged)
    #expect(await transport.calls(for: lanHost).isEmpty)
    #expect(await transport.calls(for: vpnHost).isEmpty)

    // Case 2: LAN -> VPN -> LAN rotation bumps monitor generation even back on same endpoint.
    await monitor.reconcile(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      isRunning: false
    )
    let freshLanUpdate = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(freshLanUpdate)
    let rowGen1Input = state.makeFleetBrowserBuildInput(now: now)
    let rowGen1Built = try #require(AppState.buildFleetBrowserDataset(from: rowGen1Input))
    let rowGen1 = try #require(rowGen1Built.dataset.rows.first { $0.serverID == bgProfile.id })
    let previewGen1 = await state.prepareFleetBatchPreview(
      action: .pause,
      rows: [rowGen1],
      presentSheet: false
    )
    #expect(previewGen1?.totalEligibleCount == 1)

    // Rotate LAN -> VPN -> LAN inside FleetMonitor without pushing updates to AppState.
    await transport.setReachable(false, for: lanHost)
    await transport.setReachable(true, for: vpnHost)
    let rotatedVPN = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    #expect(rotatedVPN.activeEndpoint?.id == vpnAlt.id)
    await transport.setReachable(true, for: lanHost)
    await transport.setReachable(false, for: vpnHost)
    let rotatedBackLAN = try #require(
      await monitor.pollProfileUpdateOnce(bgProfile, forceSessionFetch: true)
    )
    #expect(rotatedBackLAN.activeEndpoint?.id == bgProfile.primaryEndpoint.id)
    #expect(rotatedBackLAN.connectionGeneration > freshLanUpdate.connectionGeneration)

    await transport.resetCalls()
    let rotatedResult = await state.applyActiveFleetBatch()
    #expect(rotatedResult?.totalCounts.confirmed == 0)
    #expect(rotatedResult?.totalCounts.skipped == 1)
    #expect(
      rotatedResult?.serverResults.first?.outcomes.first?.skipReason == .serverConnectionChanged)
    #expect(await transport.calls(for: lanHost).isEmpty)
    #expect(await transport.calls(for: vpnHost).isEmpty)
  }

  @Test("Background snapshot updates block generation-0 rollback, HTTPS downgrade, and stale nil")
  @MainActor
  func backgroundSnapshotUpdateBindingIntegrity() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.update.guard")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let activeProfile = ServerProfile(name: "Active", host: "active.example.local", port: 9091)
    let httpsAlt = ServerEndpoint(
      label: "HTTPS VPN",
      host: "vpn-https.example.local",
      port: 9443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let httpAlt = ServerEndpoint(
      label: "HTTP Alt",
      host: "alt-http.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let bgProfile = ServerProfile(
      name: "RemoteBG",
      host: "lan-http.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      fleetMonitoringEnabled: true,
      alternativeEndpoints: [httpsAlt, httpAlt]
    )

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [activeProfile, bgProfile],
      selectedProfileID: activeProfile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.hitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
    state.connectionState = .connected
    state.lastSuccessfulRefreshAt = now

    func makeSnapshot(address: String, generation: UInt64) -> FleetServerSnapshot {
      FleetServerSnapshot(
        id: bgProfile.id,
        profileName: bgProfile.name,
        displayAddress: address,
        engine: .transmission,
        isSelected: false,
        isMonitoringEnabled: true,
        health: .healthy,
        isConnected: true,
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 1,
        totalTorrentCount: 1,
        errorTorrentCount: 0,
        isPTSafe: true,
        unsafeProtocols: [],
        lastErrorMessage: nil,
        lastUpdatedAt: now,
        connectionGeneration: generation,
        torrentSummaries: []
      )
    }

    // Establish monitored HTTPS VPN binding at generation 2.
    let vpnUpdate = FleetSnapshotUpdate(
      sequence: 10,
      connectionToken: bgProfile.fleetConnectionToken,
      connectionGeneration: 2,
      snapshot: makeSnapshot(address: httpsAlt.displayAddress, generation: 2),
      activeEndpoint: httpsAlt
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(vpnUpdate)
    let genAfterVPN = state.fleetConnectionGeneration(for: bgProfile.id)
    #expect(state.fleetBridge.backgroundFleetActiveEndpoints[bgProfile.id] == httpsAlt)

    // Case 1: Reject unmonitored connectionGeneration == 0 rollback attempt.
    let zeroGenUpdate = FleetSnapshotUpdate(
      sequence: 11,
      connectionToken: bgProfile.fleetConnectionToken,
      connectionGeneration: 0,
      snapshot: makeSnapshot(address: bgProfile.primaryEndpoint.displayAddress, generation: 0),
      activeEndpoint: bgProfile.primaryEndpoint
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(zeroGenUpdate)
    #expect(state.fleetBridge.backgroundFleetActiveEndpoints[bgProfile.id] == httpsAlt)
    #expect(state.backgroundFleetSnapshots[bgProfile.id]?.displayAddress == httpsAlt.displayAddress)

    // Case 2: Reject HTTPS -> HTTP downgrade even though primary endpoint uses HTTP.
    let downgradeUpdate = FleetSnapshotUpdate(
      sequence: 12,
      connectionToken: bgProfile.fleetConnectionToken,
      connectionGeneration: 3,
      snapshot: makeSnapshot(address: httpAlt.displayAddress, generation: 3),
      activeEndpoint: httpAlt
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(downgradeUpdate)
    #expect(state.fleetBridge.backgroundFleetActiveEndpoints[bgProfile.id] == httpsAlt)
    #expect(state.backgroundFleetSnapshots[bgProfile.id]?.displayAddress == httpsAlt.displayAddress)

    // Case 3: Nil activeEndpoint with higher generation clears stale endpoint even if same host.
    let nilEndpointSameAddr = FleetSnapshotUpdate(
      sequence: 13,
      connectionToken: bgProfile.fleetConnectionToken,
      connectionGeneration: 4,
      snapshot: makeSnapshot(address: httpsAlt.displayAddress, generation: 4),
      activeEndpoint: nil
    )
    state.applyBackgroundFleetSnapshotUpdateForTesting(nilEndpointSameAddr)
    #expect(state.fleetBridge.backgroundFleetActiveEndpoints[bgProfile.id] == nil)
    #expect(state.fleetConnectionGeneration(for: bgProfile.id) > genAfterVPN)
  }

  @Test("Operation History reconcile and retry eligibility match active failover endpoint")
  @MainActor
  func operationHistoryMatchesFailoverEndpointBinding() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue515.history")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let lanHost = "lan-history.example.local"
    let vpnHost = "100.64.5.40"
    let vpnAlt = ServerEndpoint(
      label: "VPN",
      host: vpnHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
    let profile = ServerProfile(
      name: "NAS",
      host: lanHost,
      port: 9091,
      rpcPath: "/transmission/rpc",
      alternativeEndpoints: [vpnAlt],
      activeEndpointID: vpnAlt.id
    )
    let logStore = InMemoryBatchOperationLogStore()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now },
      batchOperationLogStore: logStore,
      fleetReannounceRateLimiter: ReannounceRateLimiter(cooldownSeconds: 60)
    )
    state.connectionState = .connected
    state.hasCompletedFullTorrentSync = true
    state.lastSuccessfulSyncAt = now
    state.torrents = [Self.makeSeedTorrent(hash: Self.sharedHash, name: "HistoryItem")]
    state.syncFleetTelemetryCaches()

    let vpnProfile = state.effectiveConnectionProfile(for: profile)
    let vpnRecord = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: .transmission,
      serverConnectionToken: vpnProfile.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .failed,
          failureCategory: .network,
          updatedAt: now
        )
      ]
    )
    let lanRecord = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: .transmission,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .failed,
          failureCategory: .network,
          updatedAt: now
        )
      ]
    )
    try logStore.recordIntent(vpnRecord, now: now)
    try logStore.recordIntent(lanRecord, now: now)
    state.reloadBatchOperationHistory()

    // Active VPN record matches failover binding; stale LAN record is blocked.
    if case .allowed = state.retryEligibility(for: vpnRecord) {
    } else {
      Issue.record("Expected VPN record to be retry-eligible after failover")
    }
    #expect(state.retryEligibility(for: lanRecord) == .blockedServerChanged)

    let pendingVPNRecord = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: .transmission,
      serverConnectionToken: vpnProfile.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: now
        )
      ]
    )
    let pendingLANRecord = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: profile.id,
      serverEngine: .transmission,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: now
        )
      ]
    )
    try logStore.recordIntent(pendingVPNRecord, now: now)
    try logStore.recordIntent(pendingLANRecord, now: now)
    state.reloadBatchOperationHistory()
    let vpnReport = try #require(state.reconcileBatchRecord(pendingVPNRecord.id))
    let lanReport = try #require(state.reconcileBatchRecord(pendingLANRecord.id))
    #expect(vpnReport.itemResults.first?.outcome != .serverChanged)
    #expect(lanReport.itemResults.first?.outcome == .serverChanged)
    let intentRecord = state.recordBatchIntent(
      profile: profile,
      kind: .pause,
      items: [
        BatchOperationItem(
          torrentID: TorrentID(Self.sharedHash),
          status: .requested,
          updatedAt: now
        )
      ]
    )
    #expect(intentRecord?.serverConnectionToken == vpnProfile.fleetConnectionToken)
  }
}
