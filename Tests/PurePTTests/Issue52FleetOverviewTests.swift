import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class AppFleetMockTransport: RPCTransport, @unchecked Sendable {
  typealias Handler =
    @Sendable (URLRequest, String, [String: Any]) async throws -> (
      Int, [String: Any]
    )

  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let body = request.httpBody ?? Data()
    let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    let method = json["method"] as? String ?? ""
    let arguments = json["arguments"] as? [String: Any] ?? [:]

    let (statusCode, payload) = try await handler(request, method, arguments)
    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    )
    let responseData = try JSONSerialization.data(withJSONObject: payload)
    return (responseData, response)
  }
}

@Suite("Issue 52 Fleet Overview & Cross-Server Search")
struct Issue52FleetOverviewTests {
  @Test("AppState fleetSnapshots respects opt-in monitoring and aggregates speeds")
  @MainActor
  func fleetSnapshotsAndOptIn() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue52.snapshots")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Mac", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      port: 9091,
      fleetMonitoringEnabled: false
    )
    let seedbox = ServerProfile(
      name: "Seedbox",
      host: "10.0.0.2",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let state = AppState(
      profiles: [mac, nas, seedbox],
      selectedProfileID: mac.id,
      userDefaults: defaults,
      autoStartPolling: false
    )

    let initialSnapshots = state.fleetSnapshots
    #expect(initialSnapshots.count == 3)
    #expect(initialSnapshots[0].isSelected)
    #expect(initialSnapshots[1].health == .unmonitored)
    #expect(initialSnapshots[2].health == .connecting)
    #expect(state.hasMonitoredBackgroundServers)

    state.setFleetMonitoringEnabled(true, for: nas.id)
    #expect(state.profiles.first(where: { $0.id == nas.id })?.fleetMonitoringEnabled == true)
    #expect(state.fleetSnapshot(for: nas.id)?.health == .connecting)
  }

  @Test("Quick Switcher modal gating and Fleet Overview transitions")
  @MainActor
  func quickSwitcherAndOverviewTransitions() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue52.modals")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Mac", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(name: "NAS", host: "192.168.1.50", port: 9091)
    let state = AppState(
      profiles: [mac, nas],
      selectedProfileID: mac.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.setMainWindowOpen(true)

    #expect(!state.isQuickSwitcherPresented)
    #expect(!state.isAnyModalSheetPresented)

    state.toggleQuickSwitcher()
    #expect(state.isQuickSwitcherPresented)
    #expect(state.isAnyModalSheetPresented)

    state.toggleQuickSwitcher()
    #expect(!state.isQuickSwitcherPresented)
    #expect(!state.isAnyModalSheetPresented)

    state.openFleetOverview()
    #expect(state.isFleetOverviewActive)

    state.sidebarFilter = .status(.downloading)
    #expect(!state.isFleetOverviewActive)

    state.openFleetOverview()
    #expect(state.isFleetOverviewActive)
    state.selectProfile(nas.id)
    #expect(!state.isFleetOverviewActive)
  }

  @Test("jumpToFleetTorrent handles same-server, missing torrent, and cross-server deferred sync")
  @MainActor
  func jumpToFleetTorrentFlows() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue52.jump")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let mac = ServerProfile(name: "Mac", host: "127.0.0.1", port: 9091)
    let nas = ServerProfile(
      name: "NAS",
      host: "192.168.1.50",
      port: 9091,
      fleetMonitoringEnabled: true
    )

    let targetHash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let targetID = TorrentID(targetHash)

    let transport = AppFleetMockTransport { request, method, _ in
      let host = request.url?.host ?? ""
      switch method {
      case "session-get":
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "version": "4.0.5",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        )
      case "session-stats":
        return (
          200,
          [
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
        let name = host == "192.168.1.50" ? "NAS Archive" : "Mac Archive"
        return (
          200,
          [
            "result": "success",
            "arguments": [
              "torrents": [
                [
                  "id": 1,
                  "hashString": targetHash,
                  "name": name,
                  "status": 6,
                  "percentDone": 1.0,
                  "totalSize": 4096,
                  "rateDownload": 0,
                  "rateUpload": 100,
                  "error": 0,
                  "errorString": "",
                  "trackerStats": [],
                  "labels": [],
                ]
              ]
            ],
          ]
        )
      default:
        return (200, ["result": "success", "arguments": [:]])
      }
    }

    let state = AppState(
      profiles: [mac, nas],
      selectedProfileID: mac.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)

    // Same-server jump clears hiding filter and selects/scrolls to torrent.
    state.sidebarFilter = .status(.errors)
    state.jumpToFleetTorrent(profileID: mac.id, torrentID: targetID, openInspector: true)
    #expect(state.sidebarFilter == .status(.all))
    #expect(state.selectedTorrentIDs == [targetID])
    #expect(state.keyboardScrollTargetID == targetID)
    #expect(state.isInspectorPresented)

    // Missing torrent on same server surfaces info notice.
    state.jumpToFleetTorrent(profileID: mac.id, torrentID: TorrentID("missing"))
    #expect(state.actionNotice?.style == .info)

    // Cross-server jump defers selection until full sync on the target server completes.
    state.jumpToFleetTorrent(profileID: nas.id, torrentID: targetID, openInspector: false)
    #expect(state.selectedProfileID == nas.id)
    #expect(state.pendingJumpTarget?.profileID == nas.id)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(state.pendingJumpTarget == nil)
    #expect(state.selectedTorrentIDs == [targetID])
    #expect(state.keyboardScrollTargetID == targetID)

    // Manual selectProfile cancels any pending jump target.
    state.jumpToFleetTorrent(profileID: mac.id, torrentID: targetID)
    #expect(state.pendingJumpTarget != nil)
    state.selectProfile(nas.id)
    #expect(state.pendingJumpTarget == nil)
  }

  @Test("AccessibilityFormatter.fleetServerStatusValue formats all states across locales")
  func accessibilityFleetStatusFormatting() {
    let unmonitored = FleetServerSnapshot.unmonitored(
      for: ServerProfile(name: "NAS", host: "192.168.1.2", port: 9091)
    )
    let warning = FleetServerSnapshot(
      id: UUID(),
      profileName: "Seedbox",
      displayAddress: "seed.example.com:9091",
      isSelected: false,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 1,
      errorTorrentCount: 0,
      isPTSafe: false
    )

    L10n.withLanguageMode(.english) {
      #expect(
        AccessibilityFormatter.fleetServerStatusValue(snapshot: unmonitored) == "Monitoring Off")
      #expect(
        AccessibilityFormatter.fleetServerStatusValue(snapshot: warning)
          == "Connected, PT Warning"
      )
    }

    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(AccessibilityFormatter.fleetServerStatusValue(snapshot: unmonitored) == "未开启监控")
      #expect(
        AccessibilityFormatter.fleetServerStatusValue(snapshot: warning)
          == "已连接，PT 警告"
      )
    }
  }
}
