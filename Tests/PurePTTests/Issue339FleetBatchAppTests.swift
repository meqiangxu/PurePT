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

    // Window close clears isFleetBatchSheetPresented so isAnyModalSheetPresented cannot stick.
    state.isBatchHistorySheetPresented = false
    state.isFleetBatchSheetPresented = true
    state.setMainWindowOpen(false)
    #expect(!state.isFleetBatchSheetPresented)
    #expect(!state.isAnyModalSheetPresented)
  }
}
