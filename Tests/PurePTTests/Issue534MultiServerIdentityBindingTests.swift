import Foundation
import PurePTCore
import Testing

@testable import PurePT

private actor Issue534ProxyTransport: RPCTransport {
  enum BackingDaemon: Sendable {
    case daemonA
    case daemonB
  }

  private let proxyHost: String
  private let hashA: String
  private let hashB: String
  private var activeDaemon: BackingDaemon = .daemonA
  private var daemonAAddCount = 0
  private var daemonBAddCount = 0
  private var daemonAProbeCount = 0
  private var daemonBProbeCount = 0
  private var probeWaiters:
    [UUID: (afterCount: Int, continuation: CheckedContinuation<Bool, Never>)] =
      [:]

  init(proxyHost: String, hashA: String, hashB: String) {
    self.proxyHost = proxyHost
    self.hashA = hashA
    self.hashB = hashB
  }

  func switchProxy(to daemon: BackingDaemon) {
    activeDaemon = daemon
  }

  func waitForDaemonAProbe(
    afterCount: Int,
    timeout: Duration = .seconds(5)
  ) async -> Bool {
    if daemonAProbeCount > afterCount {
      return true
    }
    let waiterID = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      await self?.finishProbeWaiter(id: waiterID, result: false)
    }
    defer { timeoutTask.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if daemonAProbeCount > afterCount {
          continuation.resume(returning: true)
          return
        }
        if Task.isCancelled {
          continuation.resume(returning: false)
          return
        }
        probeWaiters[waiterID] = (afterCount: afterCount, continuation: continuation)
      }
    } onCancel: {
      Task { [weak self] in
        await self?.finishProbeWaiter(id: waiterID, result: false)
      }
    }
  }

  private func finishProbeWaiter(id: UUID, result: Bool) {
    probeWaiters.removeValue(forKey: id)?.continuation.resume(returning: result)
  }

  func addCount(for daemon: BackingDaemon) -> Int {
    switch daemon {
    case .daemonA: return daemonAAddCount
    case .daemonB: return daemonBAddCount
    }
  }

  func probeCount(for daemon: BackingDaemon) -> Int {
    switch daemon {
    case .daemonA: return daemonAProbeCount
    case .daemonB: return daemonBProbeCount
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
    let isProxy = host == proxyHost
    let daemon = isProxy ? activeDaemon : .daemonA

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
          "alt-speed-enabled": false,
          "alt-speed-down": 500,
          "alt-speed-up": 500,
          "download-dir": "/downloads/\(host)",
          "rpc-version": 17,
          "version": "4.0.5",
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 0,
          "downloadSpeed": 0,
          "pausedTorrentCount": 0,
          "torrentCount": isProxy ? 1 : 0,
          "uploadSpeed": 0,
        ],
      ]
    case "free-space":
      let queriedPath = args["path"] as? String ?? "/downloads/\(host)"
      payload = [
        "result": "success",
        "arguments": [
          "path": queriedPath,
          "size-bytes": 50_000_000_000,
        ],
      ]
    case "torrent-get":
      if isProxy {
        switch daemon {
        case .daemonA:
          daemonAProbeCount += 1
          let readyIDs = probeWaiters.compactMap { id, waiter in
            daemonAProbeCount > waiter.afterCount ? id : nil
          }
          for id in readyIDs {
            probeWaiters.removeValue(forKey: id)?.continuation.resume(returning: true)
          }
          payload = [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 10,
                  "name": "Existing on Daemon A",
                  "hashString": hashA,
                  "status": 6,
                  "rateDownload": 0,
                  "rateUpload": 0,
                ]
              ]
            ],
          ]
        case .daemonB:
          daemonBProbeCount += 1
          payload = [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 20,
                  "name": "Existing on Daemon B",
                  "hashString": hashB,
                  "status": 6,
                  "rateDownload": 0,
                  "rateUpload": 0,
                ]
              ]
            ],
          ]
        }
      } else {
        payload = ["result": "success", "arguments": ["torrents": []]]
      }
    case "torrent-add":
      if isProxy {
        switch daemon {
        case .daemonA: daemonAAddCount += 1
        case .daemonB: daemonBAddCount += 1
        }
      }
      payload = [
        "result": "success",
        "arguments": [
          "torrent-added": [
            "id": 99,
            "name": "Added Release",
            "hashString": String(repeating: "f", count: 40),
          ]
        ],
      ]
    default:
      payload = ["result": "success", "arguments": [:]]
    }

    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }
}

@Suite("Issue 534 Multi-Server Identity Binding Tests")
struct Issue534MultiServerIdentityBindingTests {
  private static func makeSource() throws -> MultiServerImportSource {
    try #require(
      MultiServerImportSource.makeMagnet(
        uri: "magnet:?xt=urn:btih:\(String(repeating: "f", count: 40))&dn=Issue534Test"
      )
    )
  }

  @MainActor
  @Test("Proxy swap from daemon A to disjoint daemon B after preflight stops add with no baseline")
  func proxySwapWithoutBaselineStopsAddToDaemonB() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue-534-swap")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let primary = ServerProfile(name: "Primary", host: "primary.lan", port: 9091)
    let proxy = ServerProfile(name: "Proxy", host: "proxy.lan", port: 9091)
    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)
    let transport = Issue534ProxyTransport(proxyHost: proxy.host, hashA: hashA, hashB: hashB)

    let appState = AppState(
      profiles: [primary, proxy],
      selectedProfileID: primary.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/downloads/primary.lan",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true

    // Confirm additional server has no historical baseline identity.
    #expect(appState.serverIdentitiesByProfileID[proxy.id] == nil)

    let source = try Self.makeSource()
    appState.openMultiServerImportReview(
      source: source,
      initialServerIDs: [primary.id, proxy.id],
      initialPaused: true
    )

    // Gate specifically on a daemon A probe issued after refresh begins, with a bounded timeout.
    let probeCountBeforeRefresh = await transport.probeCount(for: .daemonA)
    async let probeDone: Void = appState.refreshMultiServerImportProbes()
    let sawRefreshProbe = await transport.waitForDaemonAProbe(
      afterCount: probeCountBeforeRefresh,
      timeout: .seconds(30)
    )
    await probeDone
    #expect(sawRefreshProbe)

    let plan = try #require(appState.multiServerImportPlan)
    let proxyTarget = try #require(plan.targets.first { $0.serverID == proxy.id })
    #expect(proxyTarget.disposition == .ready)
    #expect(proxyTarget.identityStatus == .noBaseline)
    #expect(proxyTarget.baselineIdentity == nil)
    #expect(proxyTarget.reviewedIdentity?.sampleInfoHashes == [hashA])
    #expect(proxyTarget.reviewedIdentity?.torrentCount == 1)
    let generationBeforeSwap = appState.fleetConnectionGeneration(for: proxy.id)

    // Route the exact same proxy address to daemon B without changing profile or generation.
    await transport.switchProxy(to: .daemonB)
    #expect(appState.fleetConnectionGeneration(for: proxy.id) == generationBeforeSwap)

    let result = try #require(await appState.executeMultiServerImportReview())
    let proxyOutcome = try #require(result.targetOutcomes.first { $0.serverID == proxy.id })
    #expect(proxyOutcome.status == .failed)
    #expect(proxyOutcome.failureCategory == .staleTarget)
    #expect(proxyOutcome.submissionAttemptCount == 0)
    #expect(await transport.probeCount(for: .daemonA) >= 1)
    #expect(await transport.probeCount(for: .daemonB) == 1)
    #expect(await transport.addCount(for: .daemonA) == 0)
    #expect(await transport.addCount(for: .daemonB) == 0)
  }

  @MainActor
  @Test("Additional server with no baseline succeeds when proxy remains on daemon A")
  func unchangedProxyWithoutBaselineSucceeds() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue-534-same")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let primary = ServerProfile(name: "Primary", host: "primary.lan", port: 9091)
    let proxy = ServerProfile(name: "Proxy", host: "proxy.lan", port: 9091)
    let hashA = String(repeating: "a", count: 40)
    let hashB = String(repeating: "b", count: 40)
    let transport = Issue534ProxyTransport(proxyHost: proxy.host, hashA: hashA, hashB: hashB)

    let appState = AppState(
      profiles: [primary, proxy],
      selectedProfileID: primary.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      batchOperationLogStore: InMemoryBatchOperationLogStore()
    )
    appState.connectionState = .connected
    appState.sessionConfig = SessionConfig(
      version: "4.0.5",
      rpcVersion: 17,
      downloadDir: "/downloads/primary.lan",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )
    appState.ptSafeModeEnabled = true
    #expect(appState.serverIdentitiesByProfileID[proxy.id] == nil)

    appState.openMultiServerImportReview(
      source: try Self.makeSource(),
      initialServerIDs: [primary.id, proxy.id],
      initialPaused: true
    )
    await appState.refreshMultiServerImportProbes()

    let result = try #require(await appState.executeMultiServerImportReview())
    let proxyOutcome = try #require(result.targetOutcomes.first { $0.serverID == proxy.id })
    #expect(proxyOutcome.status == .confirmed)
    #expect(proxyOutcome.submissionAttemptCount == 1)
    #expect(await transport.addCount(for: .daemonA) == 1)
    #expect(await transport.addCount(for: .daemonB) == 0)
  }
}
