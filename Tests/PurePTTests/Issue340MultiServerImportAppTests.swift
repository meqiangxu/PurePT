import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor MultiImportAppMockTransport: RPCTransport {
  struct AddRecord: Sendable {
    let host: String
    let paused: Bool
    let labels: [String]
    let downloadDir: String?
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
  private var gatedFreeSpaceKeys: Set<String> = []
  private var enteredFreeSpaceKeys: Set<String> = []
  private var freeSpaceEnteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var freeSpaceReleaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var gatedSessionGetHosts: Set<String> = []
  private var enteredSessionGetHosts: Set<String> = []
  private var sessionGetEnteredWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var sessionGetReleaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]
  private var failSessionGetHosts: Set<String> = []
  private(set) var sessionGetCounts: [String: Int] = [:]
  private(set) var sessionSetCounts: [String: Int] = [:]
  private(set) var torrentGetCounts: [String: Int] = [:]
  private(set) var freeSpacePaths: [String: [String]] = [:]
  private var freeSpaceSizeByPath: [String: Int64] = [:]

  func configure(
    host: String,
    downloadDir: String,
    rpcVersion: Int = 17,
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
      "rpc-version": rpcVersion,
      "version": rpcVersion >= 17 ? "4.0.5" : "2.94",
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
    gatedFreeSpaceKeys.removeAll()
    for waiter in freeSpaceReleaseWaiters.values {
      waiter.resume()
    }
    freeSpaceReleaseWaiters.removeAll()
    for waiter in freeSpaceEnteredWaiters.values {
      waiter.resume()
    }
    freeSpaceEnteredWaiters.removeAll()
    gatedSessionGetHosts.removeAll()
    for waiter in sessionGetReleaseWaiters.values {
      waiter.resume()
    }
    sessionGetReleaseWaiters.removeAll()
    for waiter in sessionGetEnteredWaiters.values {
      waiter.resume()
    }
    sessionGetEnteredWaiters.removeAll()
  }

  func enableFreeSpaceGate(for host: String, path: String) {
    let key = "\(host)|\(path)"
    gatedFreeSpaceKeys.insert(key)
    enteredFreeSpaceKeys.remove(key)
  }

  func waitForFreeSpaceGateEntry(for host: String, path: String) async {
    let key = "\(host)|\(path)"
    if enteredFreeSpaceKeys.contains(key) {
      return
    }
    await withCheckedContinuation { continuation in
      freeSpaceEnteredWaiters[key] = continuation
    }
  }

  func releaseFreeSpaceGate(for host: String, path: String) {
    let key = "\(host)|\(path)"
    gatedFreeSpaceKeys.remove(key)
    if let waiter = freeSpaceReleaseWaiters.removeValue(forKey: key) {
      waiter.resume()
    }
  }

  private func pauseAtFreeSpaceGateIfNeeded(for host: String, path: String) async {
    let key = "\(host)|\(path)"
    guard gatedFreeSpaceKeys.contains(key) else { return }
    enteredFreeSpaceKeys.insert(key)
    if let waiter = freeSpaceEnteredWaiters.removeValue(forKey: key) {
      waiter.resume()
    }
    if gatedFreeSpaceKeys.contains(key) {
      await withCheckedContinuation { continuation in
        freeSpaceReleaseWaiters[key] = continuation
      }
    }
  }

  func enableSessionGetGate(for host: String) {
    gatedSessionGetHosts.insert(host)
    enteredSessionGetHosts.remove(host)
  }

  func waitForSessionGetGateEntry(for host: String) async {
    if enteredSessionGetHosts.contains(host) {
      return
    }
    await withCheckedContinuation { continuation in
      sessionGetEnteredWaiters[host] = continuation
    }
  }

  func releaseSessionGetGate(for host: String) {
    gatedSessionGetHosts.remove(host)
    if let waiter = sessionGetReleaseWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
  }

  func setSessionGetFails(_ fails: Bool, for host: String) {
    if fails {
      failSessionGetHosts.insert(host)
    } else {
      failSessionGetHosts.remove(host)
    }
  }

  private func pauseAtSessionGetGateIfNeeded(for host: String) async {
    guard gatedSessionGetHosts.contains(host) else { return }
    enteredSessionGetHosts.insert(host)
    if let waiter = sessionGetEnteredWaiters.removeValue(forKey: host) {
      waiter.resume()
    }
    if gatedSessionGetHosts.contains(host) {
      await withCheckedContinuation { continuation in
        sessionGetReleaseWaiters[host] = continuation
      }
    }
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
      await pauseAtSessionGetGateIfNeeded(for: host)
      if failSessionGetHosts.contains(host) {
        payload = ["result": "session unavailable"]
      } else {
        payload = ["result": "success", "arguments": sessionByHost[host] ?? [:]]
      }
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
      await pauseAtFreeSpaceGateIfNeeded(for: host, path: queriedPath)
      let sizeBytes = freeSpaceSizeByPath["\(host)|\(queriedPath)"] ?? 50_000_000_000
      payload = [
        "result": "success",
        "arguments": [
          "path": queriedPath,
          "size-bytes": sizeBytes,
        ],
      ]
    case "torrent-get":
      torrentGetCounts[host, default: 0] += 1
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
      addRecords.append(
        AddRecord(
          host: host,
          paused: args["paused"] as? Bool ?? false,
          labels: args["labels"] as? [String] ?? [],
          downloadDir: args["download-dir"] as? String
        )
      )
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

  func lastAddLabels(for host: String) -> [String]? {
    addRecords.last { $0.host == host }?.labels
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

  func torrentGetCount(for host: String) -> Int {
    torrentGetCounts[host, default: 0]
  }

  func lastAddDownloadDir(for host: String) -> String? {
    addRecords.last { $0.host == host }?.downloadDir
  }

  func setFreeSpace(bytes: Int64, for host: String, path: String) {
    freeSpaceSizeByPath["\(host)|\(path)"] = bytes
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
  @Test("Target Path preserves raw drafts with spaces and clearing an inherited path")
  func targetPathPreservesRawDraftsAndNormalizesOnCommit() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-path-draft")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.configure(host: "seedbox.lan", downloadDir: "/home/sb/data")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 60_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "f", count: 40))&dn=Media"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, seedbox.id],
      initialPaused: false,
      initialDownloadDir: "/inherited/path"
    )
    await appState.refreshMultiServerImportProbes()

    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/inherited/path")

    // Clearing an inherited path keeps the field blank while editing.
    appState.setMultiServerImportDownloadDir("", for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "")

    // Whitespace-only intermediate input round-trips verbatim.
    appState.setMultiServerImportDownloadDir("   ", for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "   ")

    // Typing a path with leading and trailing spaces preserves every character mid-edit.
    let typingSteps = ["/", "/M", "/Media", "/Media ", "/Media F", "/Media Files", "/Media Files "]
    for step in typingSteps {
      appState.setMultiServerImportDownloadDir(step, for: nas.id)
      #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == step)
    }

    // Committing normalizes leading/trailing whitespace on the persisted override.
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/Media Files")
    let nasDraft = try #require(
      appState.multiServerImportDrafts.first(where: { $0.serverID == nas.id })
    )
    #expect(nasDraft.downloadDirOverride == "/Media Files")

    // Clearing and committing reverts to the inherited path.
    appState.setMultiServerImportDownloadDir("", for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "")
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/inherited/path")
    let clearedDraft = try #require(
      appState.multiServerImportDrafts.first(where: { $0.serverID == nas.id })
    )
    #expect(clearedDraft.downloadDirOverride == nil)
  }

  @MainActor
  @Test("Burst of Target Path edits debounces and only probes the edited server")
  func burstPathEditsDebounceAndProbeOnlyEditedServer() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-debounce")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.configure(host: "seedbox.lan", downloadDir: "/home/sb/data")
    await transport.setFreeSpace(bytes: 99_000_000_000, for: "nas.lan", path: "/Media Files")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 80_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))&dn=Media"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, seedbox.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    let nasSessionBefore = await transport.sessionGetCount(for: "nas.lan")
    let seedboxSessionBefore = await transport.sessionGetCount(for: "seedbox.lan")
    let nasTorrentGetBefore = await transport.torrentGetCount(for: "nas.lan")
    let seedboxTorrentGetBefore = await transport.torrentGetCount(for: "seedbox.lan")
    let nasFreeSpaceBefore = await transport.queriedFreeSpacePaths(for: "nas.lan").count
    let seedboxFreeSpaceBefore = await transport.queriedFreeSpacePaths(for: "seedbox.lan").count

    let burst = ["", "/", "/M", "/Me", "/Med", "/Media", "/Media ", "/Media F", "/Media Files"]
    for step in burst {
      appState.setMultiServerImportDownloadDir(step, for: nas.id)
      #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == step)
    }

    // Immediately after burst: edited target free space cleared, unaffected server untouched,
    // and probing flag stays false during debounce sleep so Execute does not flicker disabled.
    #expect(appState.isMultiServerImportProbing == false)
    let nasDuringBurst = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    let seedboxDuringBurst = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == seedbox.id })
    )
    #expect(nasDuringBurst.availableSpace == .unknown(reason: nil))
    if case .known = seedboxDuringBurst.availableSpace {
    } else {
      Issue.record("Expected unaffected server availableSpace to remain known during edits")
    }
    #expect(await transport.queriedFreeSpacePaths(for: "nas.lan").count == nasFreeSpaceBefore)
    #expect(
      await transport.queriedFreeSpacePaths(for: "seedbox.lan").count == seedboxFreeSpaceBefore
    )

    // Wait for the single debounced destination probe to finish.
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
      if let target = appState.multiServerImportPlan?.targets.first(where: {
        $0.serverID == nas.id
      }),
        target.availableSpace == .known(bytes: 99_000_000_000, path: "/Media Files")
      {
        break
      }
      try await Task.sleep(nanoseconds: 15_000_000)
    }

    let nasPaths = await transport.queriedFreeSpacePaths(for: "nas.lan")
    let seedboxPaths = await transport.queriedFreeSpacePaths(for: "seedbox.lan")
    #expect(nasPaths.count == nasFreeSpaceBefore + 1)
    #expect(nasPaths.last == "/Media Files")
    #expect(seedboxPaths.count == seedboxFreeSpaceBefore)
    #expect(await transport.sessionGetCount(for: "nas.lan") == nasSessionBefore)
    #expect(await transport.sessionGetCount(for: "seedbox.lan") == seedboxSessionBefore)
    #expect(await transport.torrentGetCount(for: "nas.lan") == nasTorrentGetBefore)
    #expect(await transport.torrentGetCount(for: "seedbox.lan") == seedboxTorrentGetBefore)

    // Adding a trailing space keeps the draft verbatim without triggering a new probe.
    appState.setMultiServerImportDownloadDir("/Media Files ", for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/Media Files ")
    let nasAfterSpace = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    #expect(nasAfterSpace.availableSpace == .known(bytes: 99_000_000_000, path: "/Media Files"))
    #expect(await transport.queriedFreeSpacePaths(for: "nas.lan").count == nasFreeSpaceBefore + 1)
  }

  @MainActor
  @Test("Execute commits uncommitted path draft and preserves final live preflight")
  func executeCommitsPathDraftAndPreservesLivePreflight() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-execute-preflight")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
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
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 10_000_000_000
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/default",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = false

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "1", count: 40))&dn=Media"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, remote.id],
      initialPaused: false
    )
    appState.setMultiServerImportPaused(false, for: remote.id)
    await appState.refreshMultiServerImportProbes()

    // Edit path with trailing space while debounce is still pending, and enable PT Safe Mode.
    appState.setMultiServerImportDownloadDir("  /Media Files  ", for: nas.id)
    appState.ptSafeModeEnabled = true

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.targetOutcomes[0].status == .confirmed)
    #expect(await transport.lastAddDownloadDir(for: "nas.lan") == "/Media Files")
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/Media Files")
    // Final live preflight still blocks unsafe remote target.
    #expect(result.targetOutcomes[1].status == .failed)
    #expect(result.targetOutcomes[1].failureCategory == .ptSafeBlocked)
    #expect(await transport.countAdds(for: "remote.lan") == 0)
  }

  @MainActor
  @Test("Committing Target Path immediately flushes pending debounced probe")
  func commitAcceleratesPendingDebouncedProbe() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-commit-flush")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.configure(host: "seedbox.lan", downloadDir: "/home/sb/data")
    await transport.setFreeSpace(bytes: 77_000_000_000, for: "nas.lan", path: "/Fast Commit")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 10_000_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "2", count: 40))&dn=Commit"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, seedbox.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()
    let nasBefore = await transport.queriedFreeSpacePaths(for: "nas.lan").count
    let seedboxBefore = await transport.queriedFreeSpacePaths(for: "seedbox.lan").count

    appState.setMultiServerImportDownloadDir("/Fast Commit ", for: nas.id)
    #expect(await transport.queriedFreeSpacePaths(for: "nas.lan").count == nasBefore)

    // Blur/Return commits and flushes immediately instead of waiting for the 10s debounce.
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    #expect(appState.multiServerImportDownloadDirDraft(for: nas.id) == "/Fast Commit")

    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
      if let target = appState.multiServerImportPlan?.targets.first(where: {
        $0.serverID == nas.id
      }),
        target.availableSpace == .known(bytes: 77_000_000_000, path: "/Fast Commit")
      {
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    let nasPaths = await transport.queriedFreeSpacePaths(for: "nas.lan")
    let seedboxPaths = await transport.queriedFreeSpacePaths(for: "seedbox.lan")
    #expect(nasPaths.count == nasBefore + 1)
    #expect(nasPaths.last == "/Fast Commit")
    #expect(seedboxPaths.count == seedboxBefore)
  }

  @MainActor
  @Test("Replacing an active in-flight destination probe clears probing state immediately")
  func replacingInFlightDestinationProbeClearsProbingFlag() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-replace-inflight")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.setFreeSpace(bytes: 44_000_000_000, for: "nas.lan", path: "/Second Path")
    await transport.enableFreeSpaceGate(for: "nas.lan", path: "/First Path")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let appState = AppState(
      profiles: [nas],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 5_000_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "3", count: 40))&dn=Replace"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    // Start first probe immediately via commit and hold it inside getFreeSpace.
    appState.setMultiServerImportDownloadDir("/First Path", for: nas.id)
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    await transport.waitForFreeSpaceGateEntry(for: "nas.lan", path: "/First Path")
    #expect(appState.isMultiServerImportProbing == true)

    // Typing a new path replaces the active RPC task with a sleeping debounce task.
    appState.setMultiServerImportDownloadDir("/Second Path", for: nas.id)
    #expect(appState.isMultiServerImportProbing == false)

    // Releasing the superseded RPC must not write stale free space.
    await transport.releaseFreeSpaceGate(for: "nas.lan", path: "/First Path")
    await transport.releaseAllGates()
    let targetAfterRelease = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    #expect(targetAfterRelease.availableSpace == .unknown(reason: nil))
    #expect(appState.isMultiServerImportProbing == false)
  }

  @MainActor
  @Test("Concurrent full probe marking server unavailable clears stale space and skips re-probe")
  func concurrentFullProbeUnavailableAndExcludedMergeSafely() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-mid-probe-merge")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.configure(host: "seedbox.lan", downloadDir: "/home/sb/data")
    await transport.setFreeSpace(bytes: 55_000_000_000, for: "nas.lan", path: "/Edited Path")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let seedbox = ServerProfile(id: UUID(), name: "Seedbox", host: "seedbox.lan", port: 9091)
    let appState = AppState(
      profiles: [nas, seedbox],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 5_000_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "4", count: 40))&dn=Merge"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id, seedbox.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    // Gate seedbox's session-get during refresh so nas finishes probing first while refresh runs.
    await transport.setSessionGetFails(true, for: "nas.lan")
    await transport.enableSessionGetGate(for: "seedbox.lan")
    let refreshTask = Task { @MainActor in
      await appState.refreshMultiServerImportProbes()
    }
    await transport.waitForSessionGetGateEntry(for: "seedbox.lan")

    // Complete a destination probe for nas with /Edited Path before the full refresh merges.
    appState.setMultiServerImportDownloadDir("/Edited Path", for: nas.id)
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    let probeDeadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < probeDeadline {
      if appState.fleetBridge.multiServerImportProbes[nas.id]?.availableSpace
        == .known(bytes: 55_000_000_000, path: "/Edited Path")
      {
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    let nasFreeSpaceBeforeRelease = await transport.queriedFreeSpacePaths(for: "nas.lan").count
    await transport.releaseSessionGetGate(for: "seedbox.lan")
    await refreshTask.value
    await transport.releaseAllGates()

    // Unavailable full-probe result must NOT keep stale free space from the concurrent edit.
    let nasTarget = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    #expect(nasTarget.availableSpace == .unknown(reason: nil))
    #expect(
      await transport.queriedFreeSpacePaths(for: "nas.lan").count == nasFreeSpaceBeforeRelease)
  }

  @MainActor
  @Test("Dismiss and reopen keeps destination probe generations monotonic against unwinding RPC")
  func dismissReopenDestinationProbeGenerationsStayMonotonic() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue536-monotonic-gen")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "nas.lan", downloadDir: "/volume1/default")
    await transport.setFreeSpace(bytes: 11_000_000_000, for: "nas.lan", path: "/Old Review")
    await transport.setFreeSpace(bytes: 22_000_000_000, for: "nas.lan", path: "/New Review")
    await transport.enableFreeSpaceGate(for: "nas.lan", path: "/Old Review")
    await transport.enableFreeSpaceGate(for: "nas.lan", path: "/New Review")

    let nas = ServerProfile(id: UUID(), name: "NAS", host: "nas.lan", port: 9091)
    let appState = AppState(
      profiles: [nas],
      selectedProfileID: nas.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.fleetBridge.multiServerImportPathDebounceNanoseconds = 5_000_000_000
    appState.connectionState = .connected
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
        uri: "magnet:?xt=urn:btih:\(String(repeating: "5", count: 40))&dn=Monotonic"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    // Start probe T1 and hold it inside getFreeSpace.
    appState.setMultiServerImportDownloadDir("/Old Review", for: nas.id)
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    await transport.waitForFreeSpaceGateEntry(for: "nas.lan", path: "/Old Review")
    let genBeforeDismiss = try #require(
      appState.fleetBridge.multiServerImportDestinationProbeGenerations[nas.id]
    )

    // Dismiss and reopen while T1 is still unwinding.
    appState.dismissMultiServerImportSheet()
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [nas.id],
      initialPaused: false
    )
    await appState.refreshMultiServerImportProbes()

    // Start probe T2 and hold it inside getFreeSpace.
    appState.setMultiServerImportDownloadDir("/New Review", for: nas.id)
    appState.commitMultiServerImportDownloadDir(for: nas.id)
    await transport.waitForFreeSpaceGateEntry(for: "nas.lan", path: "/New Review")
    let genAfterReopen = try #require(
      appState.fleetBridge.multiServerImportDestinationProbeGenerations[nas.id]
    )
    #expect(genAfterReopen > genBeforeDismiss)
    #expect(appState.isMultiServerImportProbing == true)

    // Unwinding T1 must NOT clear T2's active probing state or task slot.
    await transport.releaseFreeSpaceGate(for: "nas.lan", path: "/Old Review")
    try await Task.sleep(nanoseconds: 25_000_000)
    #expect(appState.isMultiServerImportProbing == true)
    #expect(appState.fleetBridge.multiServerImportDestinationProbeTasks[nas.id] != nil)

    // Releasing T2 populates the new review's space and clears probing state.
    await transport.releaseFreeSpaceGate(for: "nas.lan", path: "/New Review")
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
      if appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })?
        .availableSpace == .known(bytes: 22_000_000_000, path: "/New Review")
      {
        break
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    let target = try #require(
      appState.multiServerImportPlan?.targets.first(where: { $0.serverID == nas.id })
    )
    #expect(target.availableSpace == .known(bytes: 22_000_000_000, path: "/New Review"))
    #expect(appState.isMultiServerImportProbing == false)
    await transport.releaseAllGates()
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

  @MainActor
  @Test("Pure-v2 qBittorrent cached and fresh probes skip duplicates and block ambiguous prefixes")
  func pureV2QBittorrentCachedAndFreshProbesPreventDuplicateMutations() async throws {
    let rootA = String(repeating: "1", count: 32)
    let rootB = String(repeating: "2", count: 32)
    let fileTree =
      "d5:A.bind0:d6:lengthi16384e11:pieces root32:\(rootA)ee"
      + "5:B.bind0:d6:lengthi16384e11:pieces root32:\(rootB)eee"
    let info =
      "d9:file tree\(fileTree)"
      + "12:meta versioni2e"
      + "4:name10:Example-v2"
      + "12:piece lengthi16384e"
      + "7:privatei1ee"
    let torrentData = Data(
      "d8:announce27:https://tracker.example/ann4:info\(info)12:piece layersdee".utf8
    )
    let parsed = try TorrentFileParser.parse(data: torrentData)
    let v2Hash = try #require(parsed.infoHash?.lowercased())
    #expect(v2Hash.count == 64)
    let truncated = String(v2Hash.prefix(40))
    let truncatedID = try #require(TorrentID(validating: truncated))
    let fullID = try #require(TorrentID(validating: v2Hash))
    let wrongV2 = String(v2Hash.prefix(63)) + (v2Hash.hasSuffix("0") ? "1" : "0")
    let source = MultiServerImportSource.torrentFile(metadata: parsed, selectedFileIndices: [0])

    let scenarios: [(label: String, infoJSON: String, cachedID: TorrentID, expectBlocked: Bool)] = [
      (
        "truncated-wire-match",
        """
        [{
          "hash":"\(truncated)",
          "infohash_v1":"",
          "infohash_v2":"\(v2Hash)",
          "name":"Existing v2"
        }]
        """,
        truncatedID,
        false
      ),
      (
        "full-v2-wire-match",
        """
        [{
          "hash":"\(v2Hash)",
          "infohash_v1":"",
          "infohash_v2":"\(v2Hash)",
          "name":"Existing Full v2"
        }]
        """,
        fullID,
        false
      ),
      (
        "ambiguous-prefix-collision",
        """
        [{
          "hash":"\(truncated)",
          "infohash_v1":"",
          "infohash_v2":"\(wrongV2)",
          "name":"Colliding"
        }]
        """,
        truncatedID,
        true
      ),
    ]

    for scenario in scenarios {
      let isolated = try TestUserDefaults.makeIsolated(scope: "issue533-\(scenario.label)")
      defer {
        TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
      }

      let transport = QBTMultiImportAppMockTransport(infoJSON: scenario.infoJSON)
      let profile = ServerProfile(
        id: UUID(),
        name: "qBT",
        host: "qbt.lan",
        port: 8080,
        username: "admin",
        password: "secret",
        engine: .qbittorrent
      )
      let appState = AppState(
        profiles: [profile],
        selectedProfileID: profile.id,
        transport: transport,
        userDefaults: isolated.defaults,
        autoStartPolling: false,
        batchOperationLogStore: InMemoryBatchOperationLogStore()
      )
      appState.connectionState = .connected
      appState.sessionConfig = SessionConfig(
        version: "5.2.2",
        rpcVersion: 2,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
      appState.sessionStats = SessionStats(
        activeTorrentCount: 0,
        downloadSpeed: 0,
        pausedTorrentCount: 1,
        torrentCount: 1,
        uploadSpeed: 0
      )
      appState.torrents = [
        Torrent(
          id: scenario.cachedID,
          name: "Cached v2",
          status: .stopped,
          percentDone: 1,
          totalSize: 32_768,
          leftUntilDone: 0,
          rateDownload: 0,
          rateUpload: 0,
          uploadRatio: 1,
          uploadedEver: 0,
          downloadedEver: 32_768,
          eta: -1,
          error: 0,
          errorString: "",
          downloadDir: "/downloads",
          addedDate: 0,
          trackerStats: [],
          hashString: scenario.cachedID.rawValue
        )
      ]
      appState.ptSafeModeEnabled = true

      // Cached initial probe triggered by openMultiServerImportReview.
      appState.openMultiServerImportReview(
        source: source,
        initialServerIDs: [profile.id],
        initialPaused: false
      )
      await appState.fleetBridge.multiServerImportProbeTask?.value
      let cachedPlan = try #require(appState.multiServerImportPlan, "\(scenario.label)")
      if scenario.expectBlocked {
        if case .blocked = cachedPlan.targets[0].disposition {
        } else {
          Issue.record("Expected cached probe to block \(scenario.label)")
        }
      } else {
        #expect(cachedPlan.targets[0].disposition == .skippedDuplicate, "\(scenario.label)")
      }
      #expect(await transport.infoCount >= 1, "\(scenario.label)")

      // Fresh probe via refreshMultiServerImportProbes.
      await appState.refreshMultiServerImportProbes()
      let freshPlan = try #require(appState.multiServerImportPlan, "\(scenario.label)")
      if scenario.expectBlocked {
        if case .blocked = freshPlan.targets[0].disposition {
        } else {
          Issue.record("Expected fresh probe to block \(scenario.label)")
        }
      } else {
        #expect(freshPlan.targets[0].disposition == .skippedDuplicate, "\(scenario.label)")
      }

      // Attempting execute must never add, change priorities, or start the existing torrent.
      _ = await appState.executeMultiServerImportReview()
      #expect(await transport.addCount == 0, "\(scenario.label)")
      #expect(await transport.filePrioCount == 0, "\(scenario.label)")
      #expect(await transport.startCount == 0, "\(scenario.label)")
    }
  }

  @MainActor
  @Test("Selecting None clears inherited category for one qBittorrent target only (#520)")
  func clearingCategoryRemovesOnlySelectedTargetCategory() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue520-clear-category")
    defer {
      TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = ServerProfile(
      id: UUID(),
      name: "qBT A",
      host: "qbt-a.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "qBT B",
      host: "qbt-b.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = QBTCategoryReviewMockTransport()
    let appState = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "5.2.2",
      rpcVersion: 2,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.sessionStats = SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 0,
      uploadSpeed: 0
    )
    appState.torrents = []
    appState.ptSafeModeEnabled = true

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "d", count: 40))&dn=CategoryTest"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [serverA.id, serverB.id],
      initialPaused: false,
      initialCategory: "Movies"
    )
    await appState.fleetBridge.multiServerImportProbeTask?.value

    let initialPlan = try #require(appState.multiServerImportPlan)
    let initialA = try #require(initialPlan.targets.first { $0.serverID == serverA.id })
    let initialB = try #require(initialPlan.targets.first { $0.serverID == serverB.id })
    #expect(initialA.effectiveCategory == "Movies")
    #expect(initialB.effectiveCategory == "Movies")
    #expect(initialA.categoriesLoaded == true)
    #expect(initialB.categoriesLoaded == true)

    // Selecting "None" passes "" which must explicitly clear serverA only.
    appState.setMultiServerImportCategory("", for: serverA.id)
    let clearedPlan = try #require(appState.multiServerImportPlan)
    #expect(clearedPlan.targets.first { $0.serverID == serverA.id }?.effectiveCategory == nil)
    #expect(clearedPlan.targets.first { $0.serverID == serverB.id }?.effectiveCategory == "Movies")

    // Re-probing must preserve the explicit clear for serverA and inheritance for serverB.
    await appState.refreshMultiServerImportProbes()
    let refreshedPlan = try #require(appState.multiServerImportPlan)
    #expect(refreshedPlan.targets.first { $0.serverID == serverA.id }?.effectiveCategory == nil)
    #expect(
      refreshedPlan.targets.first { $0.serverID == serverB.id }?.effectiveCategory == "Movies"
    )

    // Selecting an explicit category overrides, and blank input clears again.
    appState.setMultiServerImportCategory("TV", for: serverA.id)
    #expect(
      appState.multiServerImportPlan?.targets.first { $0.serverID == serverA.id }?.effectiveCategory
        == "TV"
    )
    appState.setMultiServerImportCategory("   ", for: serverA.id)
    #expect(
      appState.multiServerImportPlan?.targets.first { $0.serverID == serverA.id }?.effectiveCategory
        == nil
    )

    // Invalid non-blank input with a newline must not clear serverB's inherited category.
    appState.setMultiServerImportCategory("Movies\nHD", for: serverB.id)
    #expect(
      appState.multiServerImportPlan?.targets.first { $0.serverID == serverB.id }?.effectiveCategory
        == "Movies"
    )

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)

    let fieldsA = try #require(await transport.lastAddFields(for: "qbt-a.example"))
    let fieldsB = try #require(await transport.lastAddFields(for: "qbt-b.example"))
    #expect(fieldsA["category"] == nil)
    #expect(fieldsB["category"] == "Movies")
  }

  @MainActor
  @Test("AddTorrentSheet keeps explicit paused choice separate from fallback default")
  func multiServerPausedHandoffKeepsExplicitOverrideSeparateFromFallbackDefault() {
    let explicitPausedOverFalseDefault = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: true,
      defaultPaused: false
    )
    #expect(explicitPausedOverFalseDefault.defaultPaused == false)
    #expect(explicitPausedOverFalseDefault.explicitPaused == true)

    let explicitStartOverTrueDefault = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: false,
      defaultPaused: true
    )
    #expect(explicitStartOverTrueDefault.defaultPaused == true)
    #expect(explicitStartOverTrueDefault.explicitPaused == false)

    let fallbackOnlyTrue = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: nil,
      defaultPaused: true
    )
    #expect(fallbackOnlyTrue.defaultPaused == true)
    #expect(fallbackOnlyTrue.explicitPaused == nil)

    let fallbackOnlyFalse = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: nil,
      defaultPaused: false
    )
    #expect(fallbackOnlyFalse.defaultPaused == false)
    #expect(fallbackOnlyFalse.explicitPaused == nil)
  }

  @MainActor
  @Test("Explicit Add paused overrides tracker Start Immediately in multi-server review")
  func explicitAddPausedOverridesTrackerStartImmediatelyInMultiServerReview() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue521-explicit-paused")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let (serverA, serverB, transport, appState) = makeMultiServerPausedReviewHarness(
      defaults: isolated.defaults,
      pausedPreference: .startImmediately
    )
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "e", count: 40))"
          + "&dn=PausedOverride&tr=https%3A%2F%2Ftracker.alpha.example%2Fannounce"
      )
    )
    let handoff = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: true,
      defaultPaused: true
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [serverA.id, serverB.id],
      initialPaused: handoff.defaultPaused,
      initialPausedOverride: handoff.explicitPaused
    )
    await appState.fleetBridge.multiServerImportProbeTask?.value

    #expect(
      appState.multiServerImportDrafts.first { $0.serverID == serverA.id }?.pausedOverride == true
    )
    #expect(
      appState.multiServerImportDrafts.first { $0.serverID == serverB.id }?.pausedOverride == nil
    )

    let initialPlan = try #require(appState.multiServerImportPlan)
    let targetA = try #require(initialPlan.targets.first { $0.serverID == serverA.id })
    let targetB = try #require(initialPlan.targets.first { $0.serverID == serverB.id })
    #expect(targetA.isAdditionalCopy == false)
    #expect(targetA.proposedPaused == true)
    #expect(targetB.isAdditionalCopy == true)
    #expect(targetB.proposedPaused == true)

    await appState.refreshMultiServerImportProbes()
    let refreshedPlan = try #require(appState.multiServerImportPlan)
    #expect(refreshedPlan.targets.first { $0.serverID == serverA.id }?.proposedPaused == true)
    #expect(refreshedPlan.targets.first { $0.serverID == serverB.id }?.proposedPaused == true)

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)

    let fieldsA = try #require(await transport.lastAddFields(for: "qbt-a.example"))
    let fieldsB = try #require(await transport.lastAddFields(for: "qbt-b.example"))
    #expect(fieldsA["stopped"] == "true")
    #expect(fieldsB["stopped"] == "true")
  }

  @MainActor
  @Test("Explicit start overrides tracker Add Paused and keeps additional copy paused")
  func explicitStartOverridesTrackerAddPausedInMultiServerReview() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue521-explicit-start")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let serverC = ServerProfile(
      name: "qBittorrent C",
      host: "qbt-c.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let (serverA, serverB, transport, appState) = makeMultiServerPausedReviewHarness(
      defaults: isolated.defaults,
      pausedPreference: .addPaused,
      extraProfiles: [serverC]
    )
    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "f", count: 40))"
          + "&dn=StartOverride&tr=https%3A%2F%2Ftracker.alpha.example%2Fannounce"
      )
    )
    let handoff = AddTorrentSheet.multiServerPausedHandoff(
      explicitPausedOverride: false,
      defaultPaused: false
    )
    // Leading stale ID and duplicate first ID must still seed serverA only.
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [UUID(), serverA.id, serverA.id, serverB.id],
      initialPaused: handoff.defaultPaused,
      initialPausedOverride: handoff.explicitPaused
    )
    await appState.fleetBridge.multiServerImportProbeTask?.value

    #expect(
      appState.multiServerImportDrafts.first { $0.serverID == serverA.id }?.pausedOverride == false
    )
    #expect(
      appState.multiServerImportDrafts.first { $0.serverID == serverB.id }?.pausedOverride == nil
    )
    #expect(
      appState.multiServerImportDrafts.first { $0.serverID == serverC.id }?.pausedOverride == nil
    )

    let initialPlan = try #require(appState.multiServerImportPlan)
    let targetA = try #require(initialPlan.targets.first { $0.serverID == serverA.id })
    let targetB = try #require(initialPlan.targets.first { $0.serverID == serverB.id })
    let targetC = try #require(initialPlan.targets.first { $0.serverID == serverC.id })
    #expect(targetA.isAdditionalCopy == false)
    #expect(targetA.proposedPaused == false)
    #expect(targetB.isAdditionalCopy == true)
    #expect(targetB.proposedPaused == true)
    #expect(targetC.disposition == .excludedByUser)

    await appState.refreshMultiServerImportProbes()
    let refreshedPlan = try #require(appState.multiServerImportPlan)
    #expect(refreshedPlan.targets.first { $0.serverID == serverA.id }?.proposedPaused == false)
    #expect(refreshedPlan.targets.first { $0.serverID == serverB.id }?.proposedPaused == true)

    // Excluding serverA must not transfer its explicit override to serverB.
    appState.setMultiServerImportIncluded(false, for: serverA.id)
    let withoutA = try #require(appState.multiServerImportPlan)
    #expect(withoutA.targets.first { $0.serverID == serverB.id }?.isAdditionalCopy == false)
    #expect(withoutA.targets.first { $0.serverID == serverB.id }?.proposedPaused == true)

    appState.setMultiServerImportIncluded(true, for: serverA.id)
    await appState.fleetBridge.multiServerImportProbeTask?.value
    let restored = try #require(appState.multiServerImportPlan)
    #expect(restored.targets.first { $0.serverID == serverA.id }?.proposedPaused == false)
    #expect(restored.targets.first { $0.serverID == serverB.id }?.proposedPaused == true)

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)

    let fieldsA = try #require(await transport.lastAddFields(for: "qbt-a.example"))
    let fieldsB = try #require(await transport.lastAddFields(for: "qbt-b.example"))
    #expect(fieldsA["stopped"] == "false")
    #expect(fieldsB["stopped"] == "true")
  }

  @MainActor
  @Test("Missing explicit override preserves tracker paused preference in both directions")
  func missingExplicitOverridePreservesTrackerPreference() async throws {
    let cases: [(preference: TrackerPausedPreference, fallback: Bool, expectedFirst: String)] = [
      (.startImmediately, true, "false"),
      (.addPaused, false, "true"),
    ]
    for (index, testCase) in cases.enumerated() {
      let isolated = try TestUserDefaults.makeIsolated(scope: "issue521-no-override-\(index)")
      defer {
        TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
      }

      let (serverA, serverB, transport, appState) = makeMultiServerPausedReviewHarness(
        defaults: isolated.defaults,
        pausedPreference: testCase.preference
      )
      let source = try #require(
        MultiServerImportSource.makeMagnet(
          uri: "magnet:?xt=urn:btih:\(String(repeating: index == 0 ? "1" : "2", count: 40))"
            + "&dn=InheritRule&tr=https%3A%2F%2Ftracker.alpha.example%2Fannounce"
        )
      )
      let handoff = AddTorrentSheet.multiServerPausedHandoff(
        explicitPausedOverride: nil,
        defaultPaused: testCase.fallback
      )
      appState.openMultiServerImportReview(
        source: source,
        initialServerIDs: [serverA.id, serverB.id],
        initialPaused: handoff.defaultPaused,
        initialPausedOverride: handoff.explicitPaused
      )
      await appState.fleetBridge.multiServerImportProbeTask?.value

      #expect(
        appState.multiServerImportDrafts.first { $0.serverID == serverA.id }?.pausedOverride == nil
      )
      #expect(
        appState.multiServerImportDrafts.first { $0.serverID == serverB.id }?.pausedOverride == nil
      )

      let plan = try #require(appState.multiServerImportPlan)
      let expectedBool = testCase.expectedFirst == "true"
      #expect(plan.targets.first { $0.serverID == serverA.id }?.proposedPaused == expectedBool)
      #expect(plan.targets.first { $0.serverID == serverB.id }?.proposedPaused == true)

      let result = try #require(await appState.executeMultiServerImportReview())
      #expect(result.totalCounts.confirmed == 2)
      #expect(result.totalCounts.failed == 0)

      let fieldsA = try #require(await transport.lastAddFields(for: "qbt-a.example"))
      let fieldsB = try #require(await transport.lastAddFields(for: "qbt-b.example"))
      #expect(fieldsA["stopped"] == testCase.expectedFirst)
      #expect(fieldsB["stopped"] == "true")
    }
  }

  @MainActor
  @Test("Multi-server review warns on RPC 15 dropped labels before adding to RPC 17 (#535)")
  func mixedCapabilityLabelsWarningAppearsBeforeExecution() async throws {
    let isolated = try TestUserDefaults.makeIsolated(scope: "issue535-mixed-labels")
    defer { TestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName) }

    let transport = MultiImportAppMockTransport()
    await transport.configure(host: "tx17.lan", downloadDir: "/volume1/tx17", rpcVersion: 17)
    await transport.configure(host: "tx15.lan", downloadDir: "/volume1/tx15", rpcVersion: 15)

    let tx17 = ServerProfile(id: UUID(), name: "TX 17", host: "tx17.lan", port: 9091)
    let tx15 = ServerProfile(id: UUID(), name: "TX 15", host: "tx15.lan", port: 9091)

    let appState = AppState(
      profiles: [tx17, tx15],
      selectedProfileID: tx17.id,
      transport: transport,
      userDefaults: isolated.defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/volume1/tx17",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true

    let source = try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))&dn=MixedLabels"
      )
    )
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [tx17.id, tx15.id],
      initialPaused: false,
      initialLabels: ["PT", "4K"]
    )
    await appState.refreshMultiServerImportProbes()

    let plan = try #require(appState.multiServerImportPlan)
    let v17Target = try #require(plan.targets.first { $0.serverID == tx17.id })
    let v15Target = try #require(plan.targets.first { $0.serverID == tx15.id })

    #expect(v17Target.supportsLabels == true)
    #expect(v17Target.effectiveLabels == ["PT", "4K"])
    #expect(v17Target.localizedLabelsSummary == "PT, 4K")
    #expect(
      !v17Target.warnings.contains {
        if case .labelsUnsupported = $0 { return true }
        return false
      }
    )

    #expect(v15Target.supportsLabels == false)
    #expect(v15Target.effectiveLabels.isEmpty)
    #expect(v15Target.warnings.contains(.labelsUnsupported(requestedLabels: ["PT", "4K"])))
    L10n.withLanguageMode(.english) {
      #expect(v15Target.localizedLabelsSummary == "Unsupported")
    }

    let result = try #require(await appState.executeMultiServerImportReview())
    #expect(result.totalCounts.confirmed == 2)
    #expect(result.totalCounts.failed == 0)
    #expect(await transport.lastAddLabels(for: "tx17.lan") == ["PT", "4K"])
    #expect(await transport.lastAddLabels(for: "tx15.lan") == [])
  }

  @MainActor
  private func makeMultiServerPausedReviewHarness(
    defaults: UserDefaults,
    pausedPreference: TrackerPausedPreference,
    extraProfiles: [ServerProfile] = []
  ) -> (
    serverA: ServerProfile,
    serverB: ServerProfile,
    transport: QBTCategoryReviewMockTransport,
    appState: AppState
  ) {
    let serverA = ServerProfile(
      name: "qBittorrent A",
      host: "qbt-a.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let serverB = ServerProfile(
      name: "qBittorrent B",
      host: "qbt-b.example",
      port: 8080,
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let transport = QBTCategoryReviewMockTransport()
    let appState = AppState(
      profiles: [serverA, serverB] + extraProfiles,
      selectedProfileID: serverA.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "v5.2.2",
      rpcVersion: 2,
      downloadDir: "/downloads/qbt-a.example",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.sessionStats = SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: 0,
      uploadSpeed: 0
    )
    appState.torrents = []
    appState.ptSafeModeEnabled = true
    let trackerProfile = TrackerProfile(
      displayName: "Alpha PT",
      hostRules: [TrackerHostRule(host: "tracker.alpha.example")],
      serverID: serverA.id,
      pausedPreference: pausedPreference
    )
    let upsertResult = appState.upsertTrackerProfile(trackerProfile)
    #expect((try? upsertResult.get()) != nil)
    return (serverA, serverB, transport, appState)
  }
}

private actor QBTCategoryReviewMockTransport: RPCTransport {
  private var capturedAddFieldsByHost: [String: [String: String]] = [:]

  func lastAddFields(for host: String) -> [String: String]? {
    capturedAddFieldsByHost[host]
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url, let host = url.host else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      return try Self.httpResponse(
        url: url,
        status: 200,
        body: Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=sid-\(host); Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/version") {
      return try Self.httpResponse(url: url, status: 200, body: Data("v5.2.2".utf8))
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, status: 200, body: Data("2.11.4".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht":false,
          "pex":false,
          "lsd":false,
          "save_path":"/downloads/\(host)",
          "alt_dl_limit":0,
          "alt_up_limit":0
        }
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(prefs.utf8))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try Self.httpResponse(url: url, status: 200, body: Data("0".utf8))
    }
    if path.hasSuffix("/torrents/categories") {
      let categories = """
        {
          "Movies":{"name":"Movies","savePath":"/downloads/movies"},
          "TV":{"name":"TV","savePath":"/downloads/tv"}
        }
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(categories.utf8))
    }
    if path.hasSuffix("/torrents/info") {
      return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
    }
    if path.hasSuffix("/torrents/add") {
      if let body = request.httpBody, let text = String(data: body, encoding: .utf8) {
        capturedAddFieldsByHost[host] = Self.parseFormFields(text)
      }
      return try Self.httpResponse(url: url, status: 200, body: Data("Ok.".utf8))
    }
    return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
  }

  private static func parseFormFields(_ body: String) -> [String: String] {
    var result: [String: String] = [:]
    for pair in body.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard let rawKey = parts.first else { continue }
      let rawValue = parts.count > 1 ? String(parts[1]) : ""
      let key =
        String(rawKey)
        .replacingOccurrences(of: "+", with: " ")
        .removingPercentEncoding ?? String(rawKey)
      let value =
        rawValue
        .replacingOccurrences(of: "+", with: " ")
        .removingPercentEncoding ?? rawValue
      result[key] = value
    }
    return result
  }

  private static func httpResponse(
    url: URL,
    status: Int,
    body: Data,
    headers: [String: String] = ["Content-Type": "application/json"]
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

private actor QBTMultiImportAppMockTransport: RPCTransport {
  private let infoJSON: String
  private(set) var infoCount = 0
  private(set) var addCount = 0
  private(set) var filePrioCount = 0
  private(set) var startCount = 0

  init(infoJSON: String) {
    self.infoJSON = infoJSON
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    if path.hasSuffix("/auth/login") {
      return try Self.httpResponse(
        url: url,
        status: 200,
        body: Data("Ok.".utf8),
        headers: ["Set-Cookie": "SID=test-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/version") {
      return try Self.httpResponse(url: url, status: 200, body: Data("v5.2.2".utf8))
    }
    if path.hasSuffix("/app/webapiVersion") {
      return try Self.httpResponse(url: url, status: 200, body: Data("2.11.4".utf8))
    }
    if path.hasSuffix("/app/preferences") {
      let prefs = """
        {
          "dht":false,
          "pex":false,
          "lsd":false,
          "save_path":"/downloads",
          "alt_dl_limit":0,
          "alt_up_limit":0
        }
        """
      return try Self.httpResponse(url: url, status: 200, body: Data(prefs.utf8))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return try Self.httpResponse(url: url, status: 200, body: Data("0".utf8))
    }
    if path.hasSuffix("/torrents/categories") {
      return try Self.httpResponse(url: url, status: 200, body: Data("{}".utf8))
    }
    if path.hasSuffix("/torrents/info") {
      infoCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data(infoJSON.utf8))
    }
    if path.hasSuffix("/torrents/add") {
      addCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data("Ok.".utf8))
    }
    if path.hasSuffix("/torrents/filePrio") {
      filePrioCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    if path.hasSuffix("/torrents/start") || path.hasSuffix("/torrents/resume") {
      startCount += 1
      return try Self.httpResponse(url: url, status: 200, body: Data())
    }
    return try Self.httpResponse(url: url, status: 200, body: Data("[]".utf8))
  }

  private static func httpResponse(
    url: URL,
    status: Int,
    body: Data,
    headers: [String: String] = ["Content-Type": "application/json"]
  ) throws -> (Data, URLResponse) {
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}
