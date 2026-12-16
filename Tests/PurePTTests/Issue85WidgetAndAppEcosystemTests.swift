import Foundation
import PurePTCore
import PurePTWidget
import Testing

@testable import PurePT

#if canImport(WidgetKit) && canImport(SwiftUI)
  import SwiftUI
  import WidgetKit
#endif

private final class RecordingWidgetReloader: WidgetCenterReloading, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  func reloadStatusWidget() {
    lock.withLock { count += 1 }
  }

  var reloadCount: Int {
    lock.withLock { count }
  }
}

private final class Issue153WidgetMockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var dhtEnabled = false
  private var pexEnabled = false
  private var lpdEnabled = false
  private var altSpeedEnabled = false
  private var uploadSpeed: Int64 = 1024
  private var shouldFail = false

  func setState(
    dhtEnabled: Bool? = nil,
    pexEnabled: Bool? = nil,
    lpdEnabled: Bool? = nil,
    altSpeedEnabled: Bool? = nil,
    uploadSpeed: Int64? = nil,
    shouldFail: Bool? = nil
  ) {
    lock.withLock {
      if let dhtEnabled { self.dhtEnabled = dhtEnabled }
      if let pexEnabled { self.pexEnabled = pexEnabled }
      if let lpdEnabled { self.lpdEnabled = lpdEnabled }
      if let altSpeedEnabled { self.altSpeedEnabled = altSpeedEnabled }
      if let uploadSpeed { self.uploadSpeed = uploadSpeed }
      if let shouldFail { self.shouldFail = shouldFail }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let bodyObj =
      try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
    let method = bodyObj?["method"] as? String ?? ""
    let arguments = bodyObj?["arguments"] as? [String: Any] ?? [:]

    let snapshot = lock.withLock {
      if method == "session-set" {
        if let val = arguments["dht-enabled"] as? Bool { dhtEnabled = val }
        if let val = arguments["pex-enabled"] as? Bool { pexEnabled = val }
        if let val = arguments["lpd-enabled"] as? Bool { lpdEnabled = val }
        if let val = arguments["alt-speed-enabled"] as? Bool { altSpeedEnabled = val }
      }
      return (
        dht: dhtEnabled,
        pex: pexEnabled,
        lpd: lpdEnabled,
        alt: altSpeedEnabled,
        up: uploadSpeed,
        fail: shouldFail
      )
    }

    if snapshot.fail {
      throw URLError(.cannotConnectToHost)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }

    switch method {
    case "torrent-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "torrents": [
              {
                "id": 1,
                "hashString": "0123456789abcdef0123456789abcdef01234567",
                "name": "Debian.ISO",
                "status": 6,
                "percentDone": 1.0,
                "totalSize": 4000000000,
                "leftUntilDone": 0,
                "rateDownload": 0,
                "rateUpload": \(snapshot.up),
                "uploadRatio": 0.25,
                "uploadedEver": 1000000000,
                "downloadedEver": 4000000000,
                "eta": -1,
                "error": 0,
                "errorString": "",
                "downloadDir": "/downloads",
                "addedDate": 1732500000,
                "isPrivate": true,
                "secondsSeeding": 3600,
                "doneDate": 1732505000,
                "trackerStats": [
                  {
                    "id": 0,
                    "announce": "https://tracker.example.com/announce?passkey=secret",
                    "host": "https://tracker.example.com:443",
                    "tier": 0
                  }
                ]
              }
            ]
          }
        }
        """.utf8
      )
      return (json, response)
    case "session-stats":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "activeTorrentCount": 1,
            "downloadSpeed": 0,
            "pausedTorrentCount": 0,
            "torrentCount": 1,
            "uploadSpeed": \(snapshot.up),
            "cumulative-stats": {
              "uploadedBytes": 1000000000,
              "downloadedBytes": 4000000000,
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 3600
            },
            "current-stats": {
              "uploadedBytes": 1000000000,
              "downloadedBytes": 4000000000,
              "filesAdded": 1,
              "sessionCount": 1,
              "secondsActive": 3600
            }
          }
        }
        """.utf8
      )
      return (json, response)
    case "session-get":
      let json = Data(
        """
        {
          "result": "success",
          "arguments": {
            "version": "4.0.6",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": \(snapshot.dht),
            "pex-enabled": \(snapshot.pex),
            "lpd-enabled": \(snapshot.lpd),
            "alt-speed-enabled": \(snapshot.alt),
            "alt-speed-down": 50,
            "alt-speed-up": 50,
            "peer-port": 51413,
            "seedRatioLimit": 2.0,
            "seedRatioLimited": false,
            "idle-seeding-limit": 30,
            "idle-seeding-limit-enabled": false
          }
        }
        """.utf8
      )
      return (json, response)
    default:
      return (Data(#"{"result":"success","arguments":{}}"#.utf8), response)
    }
  }
}

@Suite("Issue #85 WidgetKit & App Ecosystem Tests")
struct Issue85WidgetAndAppEcosystemTests {
  @Test("PurePTURLRouter parses purept://errors and purept://status and AppState focuses errors")
  @MainActor
  func testURLRoutingAndAppStateErrorsFilter() throws {
    let errorsURL = try #require(URL(string: "purept://errors"))
    let statusURL = try #require(URL(string: "purept://status"))
    #expect(PurePTURLRouter.parse(errorsURL) == .success(.openErrors))
    #expect(PurePTURLRouter.parse(statusURL) == .success(.openStatus))

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-url")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    var focusCount = 0
    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      mainWindowOpener: { focusCount += 1 }
    )
    appState.handleIncomingURL(errorsURL)
    #expect(focusCount == 1)
    #expect(appState.sidebarFilter == .status(.errors))

    appState.sidebarFilter = .status(.all)
    appState.handleIncomingURL(statusURL)
    #expect(focusCount == 2)
    #expect(appState.sidebarFilter == .status(.all))
  }

  @Test("AppState publishes redacted WidgetStatusSnapshot to injected WidgetSnapshotStore")
  @MainActor
  func testAppStatePublishesWidgetSnapshot() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-widget")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-appstate-widget-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let snapshotURL = tempDir.appendingPathComponent("widget-snapshot.json")
    let widgetStore = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = RecordingWidgetReloader()

    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false,
      widgetSnapshotStore: widgetStore,
      widgetCenterReloader: reloader
    )

    let config = SessionConfig(
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      altSpeedEnabled: true,
      altSpeedDown: 50,
      altSpeedUp: 50
    )
    appState.connectionState = .connected
    appState.applyExternalSessionConfig(config)
    await appState.flushWidgetSnapshotWritesForTesting()

    let loaded = try #require(try widgetStore.loadStrict())
    #expect(loaded.isConnected)
    #expect(loaded.isPTSafe)
    #expect(loaded.isTurtleModeEnabled)
    #expect(loaded.serverID == ServerProfile.defaultLocal.id)
    #expect(reloader.reloadCount >= 1)

    appState.connectionState = .disconnected("Offline")
    appState.applyExternalSessionConfig(config)
    await appState.flushWidgetSnapshotWritesForTesting()

    let offlineLoaded = try #require(try widgetStore.loadStrict())
    #expect(!offlineLoaded.isConnected)
    #expect(!offlineLoaded.isTurtleModeEnabled)
  }

  @Test("Default unit-test AppState keeps WidgetSnapshotStore nil without touching ~/Library")
  @MainActor
  func testUninjectedAppStateDoesNotWriteWidgetSnapshots() throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue85-noop")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    #expect(appState.isSmokeIsolatedForTesting)
  }

  @Test("PurePTStore.makeSharedAppStore resolves explicit suite without mutating selectedProfileID")
  func testSharedAppStoreAndNonMutatingLookup() throws {
    let (defaults, suiteName) = try CoreTestUserDefaultsHelper.makeIsolated(scope: "issue85-store")
    defer { CoreTestUserDefaultsHelper.cleanup(defaults: defaults, suiteName: suiteName) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let p1 = ServerProfile(name: "Primary", host: "127.0.0.1", port: 9091, password: "pw1")
    let p2 = ServerProfile(name: "Secondary Seedbox", host: "10.0.0.2", port: 9091, password: "pw2")
    try store.upsertProfile(p1, credentialUpdate: .set)
    try store.upsertProfile(p2, credentialUpdate: .set)
    store.setSelectedProfileID(p1.id)

    let resolved = try store.resolveProfile(matching: "Secondary")
    #expect(resolved.id == p2.id)
    #expect(resolved.password == "pw2")
    #expect(store.selectedProfileID() == p1.id)
  }

  @Test("purept://errors and purept://status exit Fleet Overview even when filter matches")
  @MainActor
  func testURLRoutingClearsFleetOverview() throws {
    let errorsURL = try #require(URL(string: "purept://errors"))
    let statusURL = try #require(URL(string: "purept://status"))
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue153-fleet-url")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let appState = AppState(
      profiles: [.defaultLocal],
      userDefaults: defaults,
      autoStartPolling: false
    )
    appState.sidebarFilter = .status(.errors)
    appState.isFleetOverviewActive = true
    appState.handleIncomingURL(errorsURL)
    #expect(appState.sidebarFilter == .status(.errors))
    #expect(!appState.isFleetOverviewActive)

    appState.isFleetOverviewActive = true
    appState.handleIncomingURL(statusURL)
    #expect(!appState.isFleetOverviewActive)
  }

  @Test("AppState publishes widget snapshots across config, rename, bandwidth, safety, and errors")
  @MainActor
  func testWidgetSnapshotLifecycle() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue153-lifecycle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue153-appstate-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let snapshotURL = tempDir.appendingPathComponent("widget-snapshot.json")
    let widgetStore = WidgetSnapshotStore(fileURL: snapshotURL)
    let reloader = RecordingWidgetReloader()
    let transport = Issue153WidgetMockTransport()

    let p1 = ServerProfile(name: "NAS One", host: "127.0.0.1", port: 9091)
    let p2 = ServerProfile(name: "Seedbox Two", host: "10.0.0.2", port: 9091)
    let appState = AppState(
      profiles: [p1, p2],
      selectedProfileID: p1.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      widgetSnapshotStore: widgetStore,
      widgetCenterReloader: reloader
    )

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    await appState.flushWidgetSnapshotWritesForTesting()
    var snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.isConnected)
    #expect(snapshot.serverID == p1.id)
    #expect(snapshot.serverName == "NAS One")
    #expect(snapshot.isPTSafe)
    #expect(!snapshot.isTurtleModeEnabled)
    #expect(snapshot.protectedHitAndRunCount == 1)

    appState.ptSafeModeEnabled = false
    transport.setState(dhtEnabled: true)
    await appState.refresh(forceSessionFetch: true)
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(!snapshot.isPTSafe)
    #expect(snapshot.unsafeProtocols == ["DHT"])

    appState.ptSafeModeEnabled = true
    await appState.enforcePTSafeModeNow()
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.isPTSafe)
    #expect(snapshot.unsafeProtocols.isEmpty)

    appState.hitAndRunPolicy.isEnabled = false
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.protectedHitAndRunCount == 0)

    _ = await appState.updateGlobalBandwidth(SessionUpdate(altSpeedEnabled: true))
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.isTurtleModeEnabled)

    var renamed = p1
    renamed.name = "NAS Renamed"
    appState.updateProfile(renamed)
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.serverName == "NAS Renamed")

    await appState.refresh(forceSessionFetch: true, forceFullSync: true)
    transport.setState(shouldFail: true)
    await appState.refresh(forceFullSync: true)
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(!snapshot.isConnected)
    #expect(!snapshot.isTurtleModeEnabled)
    #expect(snapshot.unsafeProtocols.isEmpty)
    #expect(snapshot.totalTorrentCount == 0)
    #expect(snapshot.protectedHitAndRunCount == 0)

    appState.selectProfile(p2.id)
    await appState.flushWidgetSnapshotWritesForTesting()
    snapshot = try #require(try widgetStore.loadStrict())
    #expect(snapshot.serverID == p2.id)
    #expect(snapshot.serverName == "Seedbox Two")
    #expect(!snapshot.isConnected)
  }

  #if canImport(WidgetKit) && canImport(SwiftUI)
    @Test("PurePTStatusTimelineProvider clamps intervals and builds placeholder/live timelines")
    @MainActor
    func testWidgetTimelineProviderClampingAndEntries() throws {
      #expect(PurePTStatusTimelineProvider.sanitizedRefreshInterval(.nan) == 300)
      #expect(PurePTStatusTimelineProvider.sanitizedRefreshInterval(.infinity) == 300)
      #expect(PurePTStatusTimelineProvider.sanitizedRefreshInterval(-15) == 60)
      #expect(PurePTStatusTimelineProvider.sanitizedRefreshInterval(999_999) == 86_400)
      #expect(PurePTStatusWidget.kind == WidgetStatusSnapshot.widgetKind)

      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("purept-issue153-tl-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }
      let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("widget.json"))
      let provider = PurePTStatusTimelineProvider(snapshotStore: store, refreshIntervalSeconds: 120)
      let now = Date(timeIntervalSince1970: 1_750_000_000)

      let placeholder = provider.makePlaceholderEntry(at: now)
      #expect(placeholder.isPlaceholder)
      #expect(placeholder.snapshot == .placeholder)

      let missingEntry = provider.makeEntry(at: now)
      #expect(missingEntry.isPlaceholder)

      let saved = WidgetStatusSnapshot.build(
        profile: ServerProfile(name: "Widget Box", host: "10.0.0.4", port: 9091),
        sessionStats: SessionStats(
          activeTorrentCount: 1,
          downloadSpeed: 100,
          pausedTorrentCount: 0,
          torrentCount: 2,
          uploadSpeed: 200
        ),
        sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now
      )
      try store.save(saved)

      let timeline = provider.makeTimeline(at: now)
      #expect(timeline.entries.count == 1)
      let firstEntry = try #require(timeline.entries.first)
      #expect(!firstEntry.isPlaceholder)
      #expect(firstEntry.snapshot == saved)
      let expectedReloadDate = provider.nextRefreshDate(from: now)
      #expect(abs(expectedReloadDate.timeIntervalSince(now) - 120) < 0.001)
      #expect(
        String(describing: timeline.policy)
          == String(describing: TimelineReloadPolicy.after(expectedReloadDate))
      )

      let view = PurePTStatusWidgetView(entry: firstEntry)
      #expect(view.presentation == PurePTWidgetPresentation(snapshot: saved))
    }

    @Test("PurePTWidgetPresentation renders localized safe, unsafe, and offline states")
    func testWidgetPresentationStatesAndLocalizations() throws {
      let profile = ServerProfile(name: "PT Box", host: "10.0.0.9", port: 9091)
      let now = Date(timeIntervalSince1970: 1_750_000_000)

      let offlineSnapshot = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: nil,
        sessionConfig: nil,
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: false,
        connectionError: "Timeout connecting to https://t.example.com/announce?passkey=topsecret",
        now: now
      )
      let enOffline = L10n.withLanguageMode(.english) {
        PurePTWidgetPresentation(snapshot: offlineSnapshot)
      }
      let esOffline = L10n.withLanguageMode(.spanish) {
        PurePTWidgetPresentation(snapshot: offlineSnapshot)
      }
      let zhOffline = L10n.withLanguageMode(.simplifiedChinese) {
        PurePTWidgetPresentation(snapshot: offlineSnapshot)
      }
      #expect(enOffline.isOffline)
      #expect(enOffline.deepLinkURL == URL(string: "purept://open"))
      #expect(enOffline.turtleBadgeLabel == nil)
      #expect(enOffline.errorPillAccessibilityLabel == nil)
      #expect(!enOffline.offlineDetailText.contains("topsecret"))
      #expect(!esOffline.statusBadgeLabel.isEmpty)
      #expect(esOffline.statusBadgeLabel != enOffline.statusBadgeLabel)
      #expect(!zhOffline.statusBadgeLabel.isEmpty)
      #expect(zhOffline.statusBadgeLabel != enOffline.statusBadgeLabel)

      let errorTorrent = Torrent(
        id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
        transmissionID: 1,
        name: "Ubuntu.ISO",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 1_000,
        uploadRatio: 1.5,
        uploadedEver: 1_500_000,
        downloadedEver: 1_000_000,
        eta: -1,
        error: 2,
        errorString: "Tracker error",
        downloadDir: "/downloads",
        addedDate: 1_732_500_000,
        isPrivate: true
      )
      let unsafeSnapshot = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: SessionStats(
          activeTorrentCount: 1,
          downloadSpeed: 0,
          pausedTorrentCount: 0,
          torrentCount: 1,
          uploadSpeed: 1_000
        ),
        sessionConfig: SessionConfig(
          dhtEnabled: true,
          pexEnabled: false,
          lpdEnabled: false,
          altSpeedEnabled: true
        ),
        torrents: [errorTorrent],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now
      )
      let unsafePresentation = L10n.withLanguageMode(.english) {
        PurePTWidgetPresentation(snapshot: unsafeSnapshot)
      }
      #expect(!unsafePresentation.isOffline)
      #expect(unsafePresentation.deepLinkURL == URL(string: "purept://errors"))
      #expect(unsafePresentation.turtleBadgeLabel != nil)
      #expect(unsafePresentation.errorPillAccessibilityLabel != nil)
      #expect(unsafePresentation.statusBadgeLabel.contains("DHT"))

      let safeSnapshot = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: SessionStats(
          activeTorrentCount: 1,
          downloadSpeed: 0,
          pausedTorrentCount: 0,
          torrentCount: 1,
          uploadSpeed: 1_000
        ),
        sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now
      )
      let zhSafe = L10n.withLanguageMode(.simplifiedChinese) {
        PurePTWidgetPresentation(snapshot: safeSnapshot)
      }
      let esSafe = L10n.withLanguageMode(.spanish) {
        PurePTWidgetPresentation(snapshot: safeSnapshot)
      }
      #expect(zhSafe.deepLinkURL == URL(string: "purept://open"))
      #expect(zhSafe.statusBadgeLabel == "PT 合规保护")
      #expect(esSafe.statusBadgeLabel == "PT Seguro")
      #expect(zhSafe.errorPillAccessibilityLabel == nil)

      let appexURL = URL(
        fileURLWithPath: "/Applications/PurePT.app/Contents/PlugIns/PurePTWidgetExtension.appex"
      )
      let appexLocalized = L10n.isLocalizedBundle(
        url: appexURL,
        localizations: ["en", "es", "zh-Hans"]
      )
      #expect(appexLocalized)
      let runtime = LocalizationRuntime(systemLocaleResolver: { "es" })
      #expect(
        runtime.string(
          "PT Safe",
          isLocalizedAppBundle: appexLocalized,
          preferredLocalizations: ["es"]
        ) == esSafe.statusBadgeLabel
      )
    }
  #endif
}

private enum CoreTestUserDefaultsHelper {
  static func makeIsolated(
    scope: String
  ) throws -> (defaults: UserDefaults, suiteName: String) {
    try TestUserDefaults.makeIsolated(scope: scope)
  }

  static func cleanup(defaults: UserDefaults, suiteName: String) {
    TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName)
  }
}
