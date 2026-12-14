import AppKit
import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue 139 Audit Fixes")
@MainActor
struct Issue139AuditFixesTests {
  private static func makeTorrent(
    id: String,
    transmissionID: Int,
    name: String,
    trackerHosts: [String] = [],
    labels: [String] = []
  ) -> Torrent {
    let trackers = trackerHosts.enumerated().map { idx, host in
      TrackerStat(
        id: idx,
        announce: "https://\(host)/announce",
        scrape: "",
        host: host,
        tier: 0,
        lastAnnounceSucceeded: true,
        lastAnnounceResult: "Success",
        hasAnnounced: true
      )
    }
    return Torrent(
      id: TorrentID(id),
      transmissionID: transmissionID,
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1_000,
      downloadedEver: 1_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_700_000_000,
      trackerStats: trackers,
      labels: labels,
      hashString: id,
      isPrivate: true
    )
  }

  @Test("Fleet telemetry and aggregate avoid building torrent summaries")
  func fleetTelemetryZeroSummaryAllocation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "fleet-telemetry")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qbProfile = ServerProfile(
      name: "qBittorrent",
      host: "10.0.0.5",
      port: 8080,
      fleetMonitoringEnabled: true,
      engine: .qbittorrent
    )
    let state = AppState(
      profiles: [ServerProfile.defaultLocal, qbProfile],
      selectedProfileID: ServerProfile.defaultLocal.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.torrents = [
      Self.makeTorrent(id: "t1", transmissionID: 1, name: "Ubuntu"),
      Self.makeTorrent(id: "t2", transmissionID: 2, name: "Debian"),
    ]

    #expect(state.activeFleetSummaryBuildCountForTesting == 0)

    _ = state.fleetTelemetry(for: ServerProfile.defaultLocal.id)
    _ = state.fleetTelemetry(for: qbProfile.id)
    _ = state.fleetTelemetryList
    _ = state.fleetAggregate
    _ = state.fleetConnectionCounts
    #expect(state.activeFleetSummaryBuildCountForTesting == 0)

    let snap1 = state.activeServerFleetSnapshot
    #expect(snap1.torrentSummaries.count == 2)
    #expect(state.activeFleetSummaryBuildCountForTesting == 1)

    _ = state.activeServerFleetSnapshot
    _ = state.fleetSnapshot(for: ServerProfile.defaultLocal.id)
    #expect(state.activeFleetSummaryBuildCountForTesting == 1)
    #expect(state.fleetSnapshot(for: qbProfile.id)?.engine == .qbittorrent)

    state.torrents = [Self.makeTorrent(id: "t3", transmissionID: 3, name: "Fedora")]
    _ = state.activeServerFleetSnapshot
    #expect(state.activeFleetSummaryBuildCountForTesting == 2)
  }

  @Test("Sidebar filter, profile selection, and profile deletion exit Fleet Overview cleanly")
  func sidebarAndFleetOverviewNavigation() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "fleet-nav")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let second = ServerProfile(name: "Second", host: "10.0.0.2", port: 9091)
    let state = AppState(
      profiles: [ServerProfile.defaultLocal, second],
      selectedProfileID: ServerProfile.defaultLocal.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.torrents = [Self.makeTorrent(id: "t1", transmissionID: 1, name: "Ubuntu")]

    state.openFleetOverview()
    #expect(state.isFleetOverviewActive)

    state.selectSidebarFilter(.status(.all))
    #expect(!state.isFleetOverviewActive)

    state.connectionState = .connected
    state.openFleetOverview()
    state.selectProfile(ServerProfile.defaultLocal.id)
    #expect(!state.isFleetOverviewActive)
    #expect(state.connectionState == .connected)
    #expect(state.torrents.count == 1)

    state.openFleetOverview()
    state.deleteProfile(second.id)
    #expect(state.profiles.count == 1)
    #expect(!state.isFleetOverviewActive)
  }

  @Test("BackendCapabilities, DaemonBrandingFormatter, and localDaemonStatus reset")
  func capabilityGatingAndBranding() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "cap-branding")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let qb = ServerProfile(
      name: "Local qB",
      host: "127.0.0.1",
      port: 8080,
      engine: .qbittorrent
    )
    let state = AppState(
      profiles: [ServerProfile.defaultLocal, qb],
      selectedProfileID: ServerProfile.defaultLocal.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(state.backendCapabilities == BackendCapabilities.forEngine(.transmission))

    state.selectProfile(qb.id)
    #expect(state.backendCapabilities == BackendCapabilities.forEngine(.qbittorrent))
    #expect(state.localDaemonStatus == .unknown)

    let target = Self.makeTorrent(id: "t1", transmissionID: 1, name: "Ubuntu")
    state.torrents = [target]
    await state.setBandwidthPriority(.high, for: [target])
    #expect(state.actionNotice == nil)

    #expect(
      DaemonBrandingFormatter.versionSummary(
        engine: .qbittorrent,
        version: "5.0.0",
        rpcVersion: 0
      ) == "qBittorrent 5.0.0"
    )
    #expect(
      DaemonBrandingFormatter.versionSummary(
        engine: .transmission,
        version: "4.0.6",
        rpcVersion: 17
      ) == "Transmission 4.0.6 · RPC v17"
    )
    L10n.withLanguageMode(.english) {
      #expect(
        DaemonBrandingFormatter.disconnectedTitle(engine: .qbittorrent)
          == "Disconnected from qBittorrent"
      )
      #expect(
        DaemonBrandingFormatter.connectedBanner(engine: .qbittorrent, version: "5.0.0")
          == "Connected to qBittorrent 5.0.0"
      )
    }
  }

  @Test("QuickSwitcherNavigationPolicy handles wrap-around, IME, and fleet entry matching")
  func quickSwitcherNavigationPolicy() {
    #expect(QuickSwitcherNavigationPolicy.nextIndex(current: 0, delta: -1, count: 4) == 3)
    #expect(QuickSwitcherNavigationPolicy.nextIndex(current: 3, delta: 1, count: 4) == 0)
    #expect(QuickSwitcherNavigationPolicy.nextIndex(current: 0, delta: 1, count: 0) == 0)
    #expect(QuickSwitcherNavigationPolicy.clampedIndex(5, count: 3) == 2)
    #expect(QuickSwitcherNavigationPolicy.clampedIndex(-1, count: 3) == 0)

    #expect(
      QuickSwitcherNavigationPolicy.shouldHandleKeyEvent(
        keyCode: 125,
        modifiers: [],
        hasMarkedText: false
      )
    )
    #expect(
      !QuickSwitcherNavigationPolicy.shouldHandleKeyEvent(
        keyCode: 36,
        modifiers: [],
        hasMarkedText: true
      )
    )
    #expect(
      !QuickSwitcherNavigationPolicy.shouldHandleKeyEvent(
        keyCode: 125,
        modifiers: [.command],
        hasMarkedText: false
      )
    )

    #expect(QuickSwitcherNavigationPolicy.matchesFleetOverviewEntry(query: "fleet", locale: "en"))
    #expect(
      QuickSwitcherNavigationPolicy.matchesFleetOverviewEntry(
        query: "All Servers",
        locale: "en"
      )
    )
    #expect(
      QuickSwitcherNavigationPolicy.matchesFleetOverviewEntry(
        query: "Todos los servidores",
        locale: "es"
      )
    )
    #expect(
      QuickSwitcherNavigationPolicy.matchesFleetOverviewEntry(
        query: "全部服务器",
        locale: "zh-Hans"
      )
    )
  }

  @Test(
    "TorrentSearchIndex folds diacritics/width, indexes all trackers, and supports multi-token AND")
  func torrentSearchIndexParity() {
    var index = TorrentSearchIndex(localeIdentifier: "en")
    let torrent = Self.makeTorrent(
      id: "t1",
      transmissionID: 1,
      name: "Café Ubuntu ISO",
      trackerHosts: ["tracker1.org", "tracker2.org"],
      labels: ["ＡＢＣ"]
    )
    index.rebuild(from: [torrent], localeIdentifier: "en")
    let locale = Locale(identifier: "en")

    let q1 = TorrentSearchIndex.normalizeQuery("cafe tracker2.org", locale: locale)
    #expect(
      index.matches(
        torrent: torrent,
        normalizedQuery: q1,
        rawTrimmedQuery: "cafe tracker2.org",
        locale: locale
      )
    )

    let q2 = TorrentSearchIndex.normalizeQuery("abc ubuntu", locale: locale)
    #expect(
      index.matches(
        torrent: torrent,
        normalizedQuery: q2,
        rawTrimmedQuery: "abc ubuntu",
        locale: locale
      )
    )

    let qMiss = TorrentSearchIndex.normalizeQuery("cafe missingtoken", locale: locale)
    #expect(
      !index.matches(
        torrent: torrent,
        normalizedQuery: qMiss,
        rawTrimmedQuery: "cafe missingtoken",
        locale: locale
      )
    )
  }

  @Test("AppState.updateTableSelection computes anchor and focus in O(N)")
  func tableSelectionAnchorAndFocus() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "table-selection")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let t1 = Self.makeTorrent(id: "t1", transmissionID: 1, name: "A")
    let t2 = Self.makeTorrent(id: "t2", transmissionID: 2, name: "B")
    let t3 = Self.makeTorrent(id: "t3", transmissionID: 3, name: "C")
    let t4 = Self.makeTorrent(id: "t4", transmissionID: 4, name: "D")
    state.sortOption = .name
    state.torrents = [t1, t2, t3, t4]

    state.updateTableSelection([t2.id])
    #expect(state.selectionAnchorID == t2.id)
    #expect(state.selectionFocusID == t2.id)

    state.updateTableSelection([t2.id, t3.id, t4.id])
    #expect(state.selectionAnchorID == t2.id)
    #expect(state.selectionFocusID == t4.id)
  }

  @Test("AccessibilityFormatter and Localizable.xcstrings parity for new keys")
  func localizationAndAccessibilityParity() {
    let profile = ServerProfile(name: "Box", host: "10.0.0.1", port: 9091)
    let telemetry = FleetServerTelemetry(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      engine: .qbittorrent,
      isSelected: false,
      isMonitoringEnabled: true,
      health: .warning,
      isConnected: true,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 1,
      totalTorrentCount: 2,
      errorTorrentCount: 2,
      isPTSafe: true
    )

    for locale in ["en", "es", "zh-Hans"] {
      L10n.withLanguageMode(.system) {
        let status = AccessibilityFormatter.fleetServerStatusValue(
          telemetry: telemetry,
          locale: locale
        )
        #expect(!status.isEmpty)
        for key in ["Connecting...", "Server", "Remote Seedbox", "Enable torrent queueing"] {
          let localized = L10n.string(key, locale: locale)
          #expect(!localized.isEmpty)
        }
      }
    }
  }
}
