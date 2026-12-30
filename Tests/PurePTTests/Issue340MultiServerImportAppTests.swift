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
  private var sessionByHost: [String: [String: Any]] = [:]
  private var failHosts: Set<String> = []
  private var failTorrentGetHosts: Set<String> = []
  private var torrentsByHost: [String: [[String: Any]]] = [:]
  private(set) var sessionGetCounts: [String: Int] = [:]
  private(set) var freeSpacePaths: [String: [String]] = [:]

  func configure(
    host: String,
    downloadDir: String,
    dhtEnabled: Bool = false,
    torrents: [[String: Any]] = [],
    shouldFailAdd: Bool = false,
    shouldFailTorrentGet: Bool = false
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
    torrentsByHost[host] = torrents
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
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": torrentsByHost[host]?.count ?? 0,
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
        payload = ["result": "success", "arguments": ["torrents": torrentsByHost[host] ?? []]]
      }
    case "torrent-add":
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

  func sessionGetCount(for host: String) -> Int {
    sessionGetCounts[host, default: 0]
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
}
