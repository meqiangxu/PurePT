import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor MultiImportAppMockTransport: RPCTransport {
  struct AddRecord: Sendable {
    let host: String
    let paused: Bool
  }

  private(set) var addRecords: [AddRecord] = []
  private(set) var totalAddRequestCounts: [String: Int] = [:]
  private var sessionByHost: [String: [String: Any]] = [:]
  private var failHosts: Set<String> = []
  private var failTorrentGetHosts: Set<String> = []
  private var refuseDisableDHTHosts: Set<String> = []
  private var challenge409OnceHosts: Set<String> = []
  private var gatedAddHosts: Set<String> = []
  private var enteredAddHosts: Set<String> = []
  private var enteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var releaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private(set) var sessionGetCounts: [String: Int] = [:]
  private(set) var sessionSetCounts: [String: Int] = [:]
  private(set) var freeSpacePaths: [String: [String]] = [:]

  func configure(
    host: String,
    downloadDir: String,
    dhtEnabled: Bool = false,
    shouldFailAdd: Bool = false,
    shouldFailTorrentGet: Bool = false,
    refuseDisableDHT: Bool = false,
    challenge409Once: Bool = false
  ) {
    sessionByHost[host] = [
      "dht-enabled": dhtEnabled,
      "pex-enabled": false,
      "lpd-enabled": false,
      "alt-speed-enabled": false,
      "alt-speed-down": 500,
      "alt-speed-up": 500,
      "download-dir": downloadDir,
      "rpc-version": 17,
      "version": "4.0.5",
    ]
    if shouldFailAdd {
      failHosts.insert(host)
    } else {
      failHosts.remove(host)
    }
    if shouldFailTorrentGet {
      failTorrentGetHosts.insert(host)
    } else {
      failTorrentGetHosts.remove(host)
    }
    if refuseDisableDHT {
      refuseDisableDHTHosts.insert(host)
    } else {
      refuseDisableDHTHosts.remove(host)
    }
    if challenge409Once {
      challenge409OnceHosts.insert(host)
    } else {
      challenge409OnceHosts.remove(host)
    }
  }

  func enableAddGate(for host: String) {
    gatedAddHosts.insert(host)
  }

  func waitForAddGateEntry(for host: String) async {
    if enteredAddHosts.contains(host) {
      return
    }
    await withCheckedContinuation { continuation in
      enteredWaiters[host] = continuation
    }
  }

  func releaseAddGate(for host: String) {
    gatedAddHosts.remove(host)
    if let waiter = releaseWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
  }

  func releaseAllGates() {
    gatedAddHosts.removeAll()
    for waiter in releaseWaiters.values {
      waiter.resume()
    }
    releaseWaiters.removeAll()
    for waiter in enteredWaiters.values {
      waiter.resume()
    }
    enteredWaiters.removeAll()
  }

  private func pauseAtAddGateIfNeeded(for host: String) async {
    guard gatedAddHosts.contains(host) else { return }
    enteredAddHosts.insert(host)
    if let waiter = enteredWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
    if gatedAddHosts.contains(host) {
      await withCheckedContinuation { continuation in
        releaseWaiters[host] = continuation
      }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let bodyDict =
      request.httpBody.flatMap {
        try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
      } ?? [:]
    let method = bodyDict["method"] as? String ?? ""
    let args = bodyDict["arguments"] as? [String: Any] ?? [:]

    let payload: [String: Any]
    switch method {
    case "session-get":
      sessionGetCounts[host, default: 0] += 1
      payload = ["result": "success", "arguments": sessionByHost[host] ?? [:]]
    case "session-set":
      sessionSetCounts[host, default: 0] += 1
      if !refuseDisableDHTHosts.contains(host) {
        var updated = sessionByHost[host] ?? [:]
        if let dht = args["dht-enabled"] as? Bool {
          updated["dht-enabled"] = dht
        }
        if let pex = args["pex-enabled"] as? Bool {
          updated["pex-enabled"] = pex
        }
        if let lpd = args["lpd-enabled"] as? Bool {
          updated["lpd-enabled"] = lpd
        }
        sessionByHost[host] = updated
      }
      payload = ["result": "success", "arguments": [:]]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": 0,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let queriedPath = args["path"] as? String ?? "/downloads"
      freeSpacePaths[host, default: []].append(queriedPath)
      payload = [
        "result": "success",
        "arguments": [
          "path": queriedPath,
          "size-bytes": 50_000_000_000,
        ],
      ]
    case "torrent-get":
      if failTorrentGetHosts.contains(host) {
        payload = ["result": "inventory unavailable"]
      } else {
        payload = ["result": "success", "arguments": ["torrents": []]]
      }
    case "torrent-add":
      totalAddRequestCounts[host, default: 0] += 1
      if challenge409OnceHosts.remove(host) != nil {
        await pauseAtAddGateIfNeeded(for: host)
        guard
          let response409 = HTTPURLResponse(
            url: url,
            statusCode: 409,
            httpVersion: "HTTP/1.1",
            headerFields: ["X-Transmission-Session-Id": "rotated-sid-\(host)"]
          )
        else {
          throw URLError(.badServerResponse)
        }
        return (Data(), response409)
      }
      await pauseAtAddGateIfNeeded(for: host)
      addRecords.append(AddRecord(host: host, paused: args["paused"] as? Bool ?? false))
      if failHosts.contains(host) {
        payload = ["result": "permission denied"]
      } else {
        payload = [
          "result": "success",
          "arguments": [
            "torrent-added": [
              "id": 1,
              "name": "Example Release",
              "hashString": String(repeating: "a", count: 40),
            ]
          ],
        ]
      }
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

  func countAdds(for host: String) -> Int {
    addRecords.filter { $0.host == host }.count
  }

  func totalAddRequests(for host: String) -> Int {
    totalAddRequestCounts[host, default: 0]
  }

  func sessionGetCount(for host: String) -> Int {
    sessionGetCounts[host, default: 0]
  }

  func sessionSetCount(for host: String) -> Int {
    sessionSetCounts[host, default: 0]
  }

  func queriedFreeSpacePaths(for host: String) -> [String] {
    freeSpacePaths[host, default: []]
  }
}

@Suite("Issue #340 Multi-Server Import Review AppState")
struct Issue340MultiServerImportAppTests {
  @MainActor
  @Test("Multi-server import never changes active profile and handles mixed outcomes once")
  func activeProfilePreservedAndMixedOutcome() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue340-app-mixed")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/nas")
    await transport.configure(
      host: "seedbox.lan",
      downloadDir: "/home/sb/data",
      shouldFailAdd: true
    )

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let alias = ServerProfile(id: UUID(), name: "NAS Alias", host: "NAS.LAN.", port: 9091)

    let appState = AppState(
      profiles: [nas, seedbox, alias],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/nas",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))&dn=Example"
      )
    )

    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, alias.id, seedbox.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    let plan = try #require(appState.multiServerImportPlan)
    #expect(appState.selectedProfileID == nas.id)
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[1].disposition == .skippedDuplicateEndpoint)
    #expect(plan.targets[2].disposition == .ready)
    #expect(plan.targets[2].proposedPaused == true)

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(appState.selectedProfileID == nas.id)
    #expect(result.isMixedResult == true)
    #expect(result.totalCounts.confirmed == 1)
    #expect(result.totalCounts.skipped == 1)
    #expect(result.totalCounts.failed == 1)
    #expect(await transport.countAdds(for: "nas.lan") == 1)
    #expect(await transport.countAdds(for: "seedbox.lan") == 1)
    #expect(appState.batchOperationRecords.count == 2)
    #expect(
      Set(appState.batchOperationRecords.compactMap(\.parentBatchID)) == [result.parentBatchID])

    appState.dismissMultiServerImportSheet()
    #expect(appState.isMultiServerImportSheetPresented == false)
    #expect(appState.multiServerImportPlan == nil)
    #expect(appState.selectedProfileID == nas.id)
  }

  @MainActor
  @Test(
    "Refresh bypasses cached active state, probes tracker presets, and surfaces inventory errors")
  func refreshLiveStateTrackerPresetAndInventoryError() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue340-app-refresh")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default", dhtEnabled: true)
    await transport.configure(
      host: "seedbox.lan",
      downloadDir: "/home/sb/data",
      shouldFailTorrentGet: true
    )

    let nas = ServerProfile(
      id: UUID(),
      name: "NAS",
      host: "nas.lan",
      port: 9091,
      downloadDirPresets: ["/volume1/movies"]
    )
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let trackerProfile = TrackerProfile(
      displayName: "MoviesPT",
      hostRules: [TrackerHostRule(host: "tracker.example.org")],
      serverID: nas.id,
      downloadDirectoryPreset: "/volume1/movies"
    )

    let appState = AppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.trackerProfiles = [trackerProfile]
    appState.connectionState = .connected
    // Cached session claims PT-safe, while the live daemon now has DHT enabled.
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/default",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))"
          + "&tr=https://tracker.example.org/announce"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, seedbox.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    let plan = try #require(appState.multiServerImportPlan)
    #expect(await transport.sessionGetCount(for: "nas.lan") >= 1)
    #expect(await transport.queriedFreeSpacePaths(for: "nas.lan").contains("/volume1/movies"))
    #expect(plan.targets[0].ptSafeStatus == .unsafe(protocols: ["DHT"]))
    if case .blocked = plan.targets[0].disposition {
    } else {
      Issue.record("Expected active server to be blocked after live refresh found DHT enabled")
    }
    #expect(plan.targets[1].disposition == .needsReview)
    #expect(
      plan.targets[1].warnings.contains {
        if case .duplicateCheckUnverified = $0 { return true }
        return false
      }
    )

    // Editing target path clears stale free space immediately before re-probe finishes.
    appState.setMultiServerImportDownloadDir("/volume1/custom", for: nas.id)
    let updatedNas = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    #expect(updatedNas.availableSpace == .unknown(reason: nil))
  }

  @MainActor
  @Test("Refresh Checks picks up live PT Safe Mode enabled after sheet opened")
  func refreshChecksPicksUpLivePTSafeMode() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue522-refresh")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/nas")
    await transport.configure(
      host: "remote.lan",
      downloadDir: "/home/remote/data",
      dhtEnabled: true,
      refuseDisableDHT: true
    )

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let remote = ServerProfile(id: UUID(), name: "Remote", host: "remote.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, remote],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/nas",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = false

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "b", count: 40))&dn=Release"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, remote.id],
      initialPaused: false
    )
    appState.setMultiServerImportPaused(false, for: remote.id)
    await appState.refreshMultiServerImportProbes()

    let initialPlan = try #require(appState.multiServerImportPlan)
    #expect(initialPlan.targets[1].disposition == .ready)

    appState.ptSafeModeEnabled = true
    await appState.refreshMultiServerImportProbes()

    let refreshedPlan = try #require(appState.multiServerImportPlan)
    #expect(refreshedPlan.targets[1].ptSafeStatus == .unsafe(protocols: ["DHT"]))
    if case .blocked = refreshedPlan.targets[1].disposition {
    } else {
      Issue.record("Expected remote target to be blocked after PT Safe Mode was enabled")
    }
  }

  @MainActor
  @Test("Enabling PT Safe Mode before confirm or while first target runs blocks unsafe remote add")
  func ptSafeModeEnabledMidExecutionBlocksSecondRemoteTarget() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue522-mid-exec")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/nas")
    await transport.configure(
      host: "remote.lan",
      downloadDir: "/home/remote/data",
      dhtEnabled: true,
      refuseDisableDHT: true
    )
    await transport.enableAddGate(for: "nas.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let remote = ServerProfile(id: UUID(), name: "Remote", host: "remote.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, remote],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/nas",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = false

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "c", count: 40))&dn=Release"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, remote.id],
      initialPaused: false
    )
    appState.setMultiServerImportPaused(false, for: remote.id)
    await appState.refreshMultiServerImportProbes()

    let plan = try #require(appState.multiServerImportPlan)
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[1].disposition == .ready)
    #expect(plan.targets[1].proposedPaused == false)

    let execTask = Task { @MainActor in
      await appState.executeMultiServerImportReview()
    }
    await transport.waitForAddGateEntry(for: "nas.lan")
    appState.ptSafeModeEnabled = true
    await transport.releaseAddGate(for: "nas.lan")

    let result = try #require(await execTask.value)
    await transport.releaseAllGates()

    #expect(result.targetOutcomes.count == 2)
    #expect(result.targetOutcomes[0].status == .confirmed)
    #expect(result.targetOutcomes[1].status == .failed)
    #expect(result.targetOutcomes[1].failureCategory == .ptSafeBlocked)
    #expect(result.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(await transport.countAdds(for: "nas.lan") == 1)
    #expect(await transport.countAdds(for: "remote.lan") == 0)
    #expect(await transport.sessionSetCount(for: "remote.lan") >= 1)
  }

  @MainActor
  @Test("Enabling PT Safe Mode during remote 409 auth blocks post-auth torrent-add retry")
  func ptSafeModeEnabledDuringRemoteAuthBlocksRetry() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue522-during-auth")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/nas")
    await transport.configure(
      host: "remote.lan",
      downloadDir: "/home/remote/data",
      dhtEnabled: true,
      refuseDisableDHT: true,
      challenge409Once: true
    )
    await transport.enableAddGate(for: "remote.lan")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let remote = ServerProfile(id: UUID(), name: "Remote", host: "remote.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, remote],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/nas",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = false

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "d", count: 40))&dn=Release"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, remote.id],
      initialPaused: false
    )
    appState.setMultiServerImportPaused(false, for: remote.id)
    await appState.refreshMultiServerImportProbes()

    let plan = try #require(appState.multiServerImportPlan)
    #expect(plan.targets[0].disposition == .ready)
    #expect(plan.targets[1].disposition == .ready)

    let execTask = Task { @MainActor in
      await appState.executeMultiServerImportReview()
    }
    await transport.waitForAddGateEntry(for: "remote.lan")
    appState.ptSafeModeEnabled = true
    await transport.releaseAddGate(for: "remote.lan")

    let result = try #require(await execTask.value)
    await transport.releaseAllGates()

    #expect(result.targetOutcomes.count == 2)
    #expect(result.targetOutcomes[0].status == .confirmed)
    #expect(result.targetOutcomes[1].status == .failed)
    #expect(result.targetOutcomes[1].failureCategory == .ptSafeBlocked)
    #expect(result.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(await transport.countAdds(for: "nas.lan") == 1)
    #expect(await transport.countAdds(for: "remote.lan") == 0)
    #expect(await transport.totalAddRequests(for: "remote.lan") == 1)

    let remoteRecord = try #require(
      appState.batchOperationRecords.first(where: { $0.serverID == remote.id })
    )
    #expect(remoteRecord.items.first?.status == .failed)
    #expect(remoteRecord.items.first?.failureCategory == .ptSafeBlocked)
  }

  @MainActor
  @Test("Confirm without Refresh Checks enforces live PT Safe Mode on remote target")
  func confirmWithoutRefreshChecksEnforcesLivePTSafeMode() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue522-no-refresh")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/nas")
    await transport.configure(
      host: "remote.lan",
      downloadDir: "/home/remote/data",
      dhtEnabled: true,
      refuseDisableDHT: true
    )

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let remote = ServerProfile(id: UUID(), name: "Remote", host: "remote.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, remote],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/nas",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = false

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))&dn=Release"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, remote.id],
      initialPaused: false
    )
    appState.setMultiServerImportPaused(false, for: remote.id)
    await appState.refreshMultiServerImportProbes()

    // Toggle PT Safe Mode on directly before confirming (no Refresh Checks click).
    appState.ptSafeModeEnabled = true

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.targetOutcomes[0].status == .confirmed)
    #expect(result.targetOutcomes[1].status == .failed)
    #expect(result.targetOutcomes[1].failureCategory == .ptSafeBlocked)
    #expect(result.targetOutcomes[1].submissionAttemptCount == 0)
    #expect(await transport.countAdds(for: "nas.lan") == 1)
    #expect(await transport.countAdds(for: "remote.lan") == 0)
  }
}
