import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue138MockTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private func makeHTTPResponse(
  url: URL,
  statusCode: Int = 200,
  headers: [String: String] = ["Content-Type": "application/json"]
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  )
}

private func makeTransmissionJSON(
  url: URL,
  payload: [String: Any]
) throws -> (Data, URLResponse) {
  let data = try JSONSerialization.data(withJSONObject: payload)
  return (data, try makeHTTPResponse(url: url))
}

private actor Issue138AsyncGate {
  private var enteredContinuation: CheckedContinuation<Void, Never>?
  private var releaseContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var cancelledWaiters: Set<UUID> = []
  private var hasEntered = false
  private var isReleased = false

  func enterAndWait() async throws {
    hasEntered = true
    enteredContinuation?.resume()
    enteredContinuation = nil
    if isReleased {
      return
    }
    try Task.checkCancellation()
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        Task { await self.registerWaiter(id: waiterID, continuation: cont) }
      }
    } onCancel: {
      Task { await self.cancelWaiter(id: waiterID) }
    }
  }

  func waitUntilEntered() async {
    if hasEntered { return }
    await withCheckedContinuation { cont in
      enteredContinuation = cont
    }
  }

  func release() {
    isReleased = true
    let waiters = releaseContinuations.values
    releaseContinuations.removeAll()
    for cont in waiters {
      cont.resume()
    }
  }

  private func registerWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
    if isReleased {
      continuation.resume()
      return
    }
    if cancelledWaiters.remove(id) != nil || Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }
    releaseContinuations[id] = continuation
  }

  private func cancelWaiter(id: UUID) {
    if let cont = releaseContinuations.removeValue(forKey: id) {
      cont.resume(throwing: CancellationError())
    } else {
      cancelledWaiters.insert(id)
    }
  }
}

@Suite("Issue 138 Multi-Backend Fleet & Concurrency")
struct Issue138FleetAndConcurrencyTests {
  @Test("AppState refreshFleetNow polls Transmission and qBittorrent and verifies PT Safe Mode")
  @MainActor
  func mixedEngineFleetRefreshAndSafeModeVerification() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue138.fleet")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let qbSafe = ServerProfile(
      name: "qB Safe",
      host: "10.0.1.10",
      port: 8080,
      rpcPath: "/api/v2",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let qbStubborn = ServerProfile(
      name: "qB Stubborn",
      host: "10.0.1.11",
      port: 8080,
      rpcPath: "/api/v2",
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )

    let transport = Issue138MockTransport { request in
      let url = try #require(request.url)
      let host = url.host ?? ""
      let path = url.path

      if host == "127.0.0.1" {
        let body = request.httpBody ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let method = json["method"] as? String ?? ""
        switch method {
        case "session-get":
          return try makeTransmissionJSON(
            url: url,
            payload: [
              "result": "success",
              "arguments": [
                "version": "4.0.6",
                "rpc-version": 17,
                "download-dir": "/downloads",
                "dht-enabled": false,
                "pex-enabled": false,
                "lpd-enabled": false,
              ],
            ]
          )
        case "session-stats":
          return try makeTransmissionJSON(
            url: url,
            payload: [
              "result": "success",
              "arguments": [
                "activeTorrentCount": 0,
                "downloadSpeed": 100,
                "pausedTorrentCount": 0,
                "torrentCount": 0,
                "uploadSpeed": 200,
              ],
            ]
          )
        default:
          return try makeTransmissionJSON(
            url: url,
            payload: ["result": "success", "arguments": ["torrents": []]]
          )
        }
      }

      if path.hasSuffix("/app/preferences") {
        let prefs =
          host == "10.0.1.10"
          ? #"{"dht":false,"pex":false,"lsd":false,"save_path":"/downloads"}"#
          : #"{"dht":true,"pex":false,"lsd":false,"save_path":"/downloads"}"#
        return (Data(prefs.utf8), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (Data("0".utf8), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/app/setPreferences") {
        return (Data(), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/transfer/info") {
        let json = """
          {
            "dl_info_speed": 1024,
            "up_info_speed": 2048,
            "dl_info_data": 0,
            "up_info_data": 0,
            "connection_status": "connected"
          }
          """
        return (Data(json.utf8), try makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/torrents/info") {
        return (Data("[]".utf8), try makeHTTPResponse(url: url))
      }
      return (Data("{}".utf8), try makeHTTPResponse(url: url))
    }

    let state = AppState(
      profiles: [mac, qbSafe, qbStubborn],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refreshFleetNow()
    #expect(state.backgroundFleetSnapshots[qbSafe.id]?.health == .healthy)
    #expect(state.backgroundFleetSnapshots[qbSafe.id]?.isPTSafe == true)
    #expect(state.backgroundFleetSnapshots[qbStubborn.id]?.health == .warning)
    #expect(state.backgroundFleetSnapshots[qbStubborn.id]?.isPTSafe == false)

    await state.enforceFleetPTSafeMode(for: qbSafe.id)
    #expect(state.actionNotice?.style == .success)

    await state.enforceFleetPTSafeMode(for: qbStubborn.id)
    #expect(state.actionNotice?.style == .warning)
  }

  @Test("Profile edit clears stale snapshot and cancelled refreshFleetNow emits no error")
  @MainActor
  func profileEditClearsSnapshotAndCancelledRefreshIsSilent() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue138.edit.cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    var nas = ServerProfile(
      name: "NAS",
      host: "10.0.2.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let gate = Issue138AsyncGate()
    let lock = NSLock()
    final class FlagBox: @unchecked Sendable {
      var shouldHang = false
    }
    let flags = FlagBox()

    let transport = Issue138MockTransport { request in
      let url = try #require(request.url)
      let hang = lock.withLock { flags.shouldHang }
      if hang, url.host == "10.0.2.99" {
        try await gate.enterAndWait()
      }
      let body = request.httpBody ?? Data()
      let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = json["method"] as? String ?? ""
      switch method {
      case "session-get":
        return try makeTransmissionJSON(
          url: url,
          payload: [
            "result": "success",
            "arguments": [
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        )
      case "session-stats":
        return try makeTransmissionJSON(
          url: url,
          payload: [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 1,
              "downloadSpeed": 500,
              "pausedTorrentCount": 0,
              "torrentCount": 1,
              "uploadSpeed": 1000,
            ],
          ]
        )
      default:
        return try makeTransmissionJSON(
          url: url,
          payload: ["result": "success", "arguments": ["torrents": []]]
        )
      }
    }

    let state = AppState(
      profiles: [mac, nas],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    await state.refreshFleetNow()
    #expect(state.backgroundFleetSnapshots[nas.id]?.isConnected == true)

    // Editing endpoint clears stale snapshot immediately
    nas.host = "10.0.2.99"
    state.updateProfile(nas)
    #expect(state.backgroundFleetSnapshots[nas.id] == nil)

    // Cancelling refreshFleetNow must not insert .error("cancelled")
    lock.withLock { flags.shouldHang = true }
    let refreshTask = Task { @MainActor in
      await state.refreshFleetNow()
    }
    await gate.waitUntilEntered()
    refreshTask.cancel()
    await refreshTask.value
    #expect(state.backgroundFleetSnapshots[nas.id] == nil)
  }

  @Test("Action cancellation rolls back optimistic state without error toast or RPC error")
  @MainActor
  func actionCancellationHygiene() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue138.action.cancel")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let torrentHash = "0123456789abcdef0123456789abcdef01234567"
    let gate = Issue138AsyncGate()

    let transport = Issue138MockTransport { request in
      let url = try #require(request.url)
      let body = request.httpBody ?? Data()
      let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = json["method"] as? String ?? ""
      switch method {
      case "session-get":
        return try makeTransmissionJSON(
          url: url,
          payload: [
            "result": "success",
            "arguments": [
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        )
      case "session-stats":
        return try makeTransmissionJSON(
          url: url,
          payload: [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 1,
              "downloadSpeed": 0,
              "pausedTorrentCount": 0,
              "torrentCount": 1,
              "uploadSpeed": 100,
            ],
          ]
        )
      case "torrent-get":
        return try makeTransmissionJSON(
          url: url,
          payload: [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 1,
                  "hashString": torrentHash,
                  "name": "Seeded ISO",
                  "status": 6,
                  "percentDone": 1.0,
                  "totalSize": 1024,
                  "rateDownload": 0,
                  "rateUpload": 100,
                  "uploadLimit": 500,
                  "uploadLimited": false,
                  "error": 0,
                  "errorString": "",
                ]
              ]
            ],
          ]
        )
      case "port-test":
        return try makeTransmissionJSON(
          url: url,
          payload: ["result": "success", "arguments": ["port-is-open": true]]
        )
      case "torrent-stop", "torrent-set":
        try await gate.enterAndWait()
        return try makeTransmissionJSON(url: url, payload: ["result": "success", "arguments": [:]])
      default:
        return try makeTransmissionJSON(url: url, payload: ["result": "success", "arguments": [:]])
      }
    }

    let state = AppState(
      profiles: [mac],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let torrent = try #require(state.torrents.first)
    #expect(torrent.status == .seed)

    let pauseTask = Task { @MainActor in
      await state.pauseTorrents([torrent], bypassHitAndRunConfirmation: true)
    }
    await gate.waitUntilEntered()
    #expect(state.pendingActionTorrentIDs.contains(torrent.id))
    #expect(state.torrents.first?.status == .stopped)

    pauseTask.cancel()
    await pauseTask.value

    #expect(state.torrents.first?.status == .seed)
    #expect(state.pendingActionTorrentIDs.isEmpty)
    #expect(state.actionNotice == nil)
    #expect(state.lastRPCErrorCategory == .none)
  }

  @Test("Sticky pendingJumpTarget clears on disconnect and manual navigation")
  @MainActor
  func pendingJumpTargetClearedOnDisconnectAndNavigation() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue138.jump")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Local", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "10.0.3.10",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let transport = Issue138MockTransport { _ in
      throw URLError(.cannotConnectToHost)
    }

    let state = AppState(
      profiles: [mac, nas],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let targetID = TorrentID("abcdef0123456789abcdef0123456789abcdef01")
    state.jumpToFleetTorrent(profileID: nas.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)

    // Disconnect clears pendingJumpTarget
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(state.pendingJumpTarget == nil)

    // openFleetOverview clears pendingJumpTarget
    state.jumpToFleetTorrent(profileID: mac.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)
    state.openFleetOverview()
    #expect(state.pendingJumpTarget == nil)

    // openServerErrors clears pendingJumpTarget
    state.jumpToFleetTorrent(profileID: nas.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)
    state.openServerErrors(for: nas.id)
    #expect(state.pendingJumpTarget == nil)

    // Changing sidebarFilter clears pendingJumpTarget
    state.jumpToFleetTorrent(profileID: mac.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)
    state.sidebarFilter = .status(.seeding)
    #expect(state.pendingJumpTarget == nil)

    // Changing searchQuery clears pendingJumpTarget
    state.jumpToFleetTorrent(profileID: nas.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)
    state.searchQuery = "ubuntu"
    #expect(state.pendingJumpTarget == nil)
  }

  @Test("applyOnboardingStep2 surfaces warning when daemon is unreachable but completes offline")
  @MainActor
  func onboardingOfflineWarningSurfacing() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue138.onboarding")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue138MockTransport { _ in
      throw URLError(.cannotConnectToHost)
    }

    let state = AppState(
      profiles: [.defaultLocal],
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.openOnboardingWizard()
    let completed = await state.applyOnboardingStep2(
      ptSafeMode: true,
      downloadDir: "/downloads/pt",
      launchAtLogin: false
    )
    state.stopPolling()

    #expect(completed)
    #expect(state.hasCompletedOnboarding)
    #expect(state.selectedProfile.downloadDirPresets.contains("/downloads/pt"))
    #expect(state.actionNotice?.style == .warning)
    #expect(state.lastRPCErrorCategory != .none)
  }
}
