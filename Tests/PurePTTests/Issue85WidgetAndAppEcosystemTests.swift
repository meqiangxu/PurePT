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
      #expect(!missingEntry.isPlaceholder)
      #expect(missingEntry.snapshot == nil)
      #expect(missingEntry.state == .unavailable(.missing))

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
      #expect(timeline.entries.count == 2)
      let firstEntry = try #require(timeline.entries.first)
      #expect(!firstEntry.isPlaceholder)
      #expect(firstEntry.snapshot == saved)
      #expect(firstEntry.state == .live(saved))
      let staleEntry = try #require(timeline.entries.last)
      #expect(
        staleEntry.date == now.addingTimeInterval(WidgetStatusSnapshot.defaultStaleAfterSeconds))
      #expect(staleEntry.state == .stale(saved))
      let expectedReloadDate = provider.nextRefreshDate(from: now)
      #expect(abs(expectedReloadDate.timeIntervalSince(now) - 120) < 0.001)
      #expect(
        String(describing: timeline.policy)
          == String(describing: TimelineReloadPolicy.after(expectedReloadDate))
      )

      let view = PurePTStatusWidgetView(entry: firstEntry)
      #expect(view.presentation == PurePTWidgetPresentation(snapshot: saved, at: now))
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
        PurePTWidgetPresentation(snapshot: offlineSnapshot, at: now)
      }
      let esOffline = L10n.withLanguageMode(.spanish) {
        PurePTWidgetPresentation(snapshot: offlineSnapshot, at: now)
      }
      let zhOffline = L10n.withLanguageMode(.simplifiedChinese) {
        PurePTWidgetPresentation(snapshot: offlineSnapshot, at: now)
      }
      #expect(enOffline.isOffline)
      #expect(!enOffline.isStale)
      #expect(enOffline.badgeState == .offline)
      let timestamp = now.formatted(
        Date.FormatStyle(date: .numeric, time: .shortened).locale(Locale(identifier: "en"))
      )
      #expect(enOffline.lastUpdatedText == "Updated \(timestamp)")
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
        PurePTWidgetPresentation(snapshot: unsafeSnapshot, at: now)
      }
      #expect(!unsafePresentation.isOffline)
      #expect(unsafePresentation.badgeState == .unsafe)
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
        PurePTWidgetPresentation(snapshot: safeSnapshot, at: now)
      }
      let esSafe = L10n.withLanguageMode(.spanish) {
        PurePTWidgetPresentation(snapshot: safeSnapshot, at: now)
      }
      #expect(zhSafe.badgeState == .safe)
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

    @Test(
      "Timeline presentation hides PT Safe on missing, corrupt, unsupported, and stale snapshots"
    )
    @MainActor
    func testIssue170TimelinePresentationControlledClock() throws {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("purept-issue170-tl-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let snapshotURL = tempDir.appendingPathComponent("widget.json")
      let store = WidgetSnapshotStore(fileURL: snapshotURL)
      let provider = PurePTStatusTimelineProvider(
        snapshotStore: store,
        refreshIntervalSeconds: 600,
        staleAfterSeconds: 300
      )
      let now = Date(timeIntervalSince1970: 1_760_000_000)

      // 1. Missing file: unavailable state with no PT Safe claim or invented speeds.
      let missingTimeline = provider.makeTimeline(at: now)
      #expect(missingTimeline.entries.count == 1)
      let missingEntry = try #require(missingTimeline.entries.first)
      #expect(!missingEntry.isPlaceholder)
      #expect(missingEntry.snapshot == nil)
      #expect(missingEntry.state == .unavailable(.missing))
      let missingUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: missingEntry).presentation
      }
      #expect(missingUI.isUnavailable)
      #expect(!missingUI.isOffline)
      #expect(!missingUI.isStale)
      #expect(missingUI.badgeState == .unavailable)
      #expect(missingUI.statusBadgeLabel == "Unavailable")
      #expect(!missingUI.statusBadgeLabel.contains("PT Safe"))
      #expect(missingUI.uploadSpeedText == "—")
      #expect(missingUI.downloadSpeedText == "—")
      #expect(missingUI.lastUpdatedText == nil)
      #expect(missingUI.deepLinkURL == URL(string: "purept://open"))

      // Preview sample data is reserved strictly for preview snapshot requests when missing.
      let previewEntry = provider.makeSnapshotEntry(isPreview: true, at: now)
      #expect(previewEntry.isPlaceholder)
      #expect(previewEntry.state == .previewPlaceholder)
      let previewUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: previewEntry).presentation
      }
      #expect(previewUI.isPreviewPlaceholder)
      #expect(previewUI.lastUpdatedText == nil)

      let nonPreviewEntry = provider.makeSnapshotEntry(isPreview: false, at: now)
      #expect(nonPreviewEntry.state == .unavailable(.missing))

      // 2. Corrupt JSON: unavailable(.corrupt) even in preview mode.
      try Data("{not-valid-json".utf8).write(to: snapshotURL)
      let corruptEntry = provider.makeEntry(at: now)
      #expect(corruptEntry.state == .unavailable(.corrupt))
      #expect(provider.makeSnapshotEntry(isPreview: true, at: now).state == .unavailable(.corrupt))
      let corruptUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: corruptEntry).presentation
      }
      let corruptEs = L10n.withLanguageMode(.spanish) {
        PurePTStatusWidgetView(entry: corruptEntry).presentation
      }
      let corruptZh = L10n.withLanguageMode(.simplifiedChinese) {
        PurePTStatusWidgetView(entry: corruptEntry).presentation
      }
      #expect(corruptUI.isUnavailable)
      #expect(corruptUI.badgeState == .unavailable)
      #expect(corruptUI.uploadSpeedText == "—")
      #expect(corruptEs.statusBadgeLabel != corruptUI.statusBadgeLabel)
      #expect(corruptZh.statusBadgeLabel != corruptUI.statusBadgeLabel)

      // 3. Unsupported schema version: unavailable(.unsupportedVersion) even in preview mode.
      let unsupported = WidgetStatusSnapshot(
        schemaVersion: 99,
        updatedAt: now,
        serverID: ServerProfile.defaultLocal.id,
        serverName: "Future Box",
        engine: .transmission,
        isConnected: true,
        isPTSafe: true,
        unsafeProtocols: [],
        isTurtleModeEnabled: false,
        uploadSpeedBytesPerSecond: 9_999_999,
        downloadSpeedBytesPerSecond: 1_000_000,
        activeTorrentCount: 1,
        seedingTorrentCount: 1,
        pausedTorrentCount: 0,
        totalTorrentCount: 1,
        errorTorrentCount: 0,
        protectedHitAndRunCount: 0,
        topHitAndRunTimers: [],
        redactedErrorSummary: nil
      )
      try store.save(unsupported)
      let unsupportedEntry = provider.makeEntry(at: now)
      #expect(unsupportedEntry.state == .unavailable(.unsupportedVersion))
      #expect(
        provider.makeSnapshotEntry(isPreview: true, at: now).state
          == .unavailable(.unsupportedVersion)
      )
      let unsupportedUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: unsupportedEntry).presentation
      }
      #expect(unsupportedUI.isUnavailable)
      #expect(unsupportedUI.unavailableTitleText == "Update required")
      #expect(unsupportedUI.uploadSpeedText == "—")

      // Minimal incompatible future-schema JSON (no v1 fields) must still classify as
      // unsupportedVersion rather than corrupt.
      try Data(#"{"schemaVersion": 2, "breakingField": true}"#.utf8).write(to: snapshotURL)
      let futureSchemaEntry = provider.makeEntry(at: now)
      #expect(futureSchemaEntry.state == .unavailable(.unsupportedVersion))
      #expect(
        provider.makeSnapshotEntry(isPreview: true, at: now).state
          == .unavailable(.unsupportedVersion)
      )
      let futureSchemaUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: futureSchemaEntry).presentation
      }
      #expect(futureSchemaUI.isUnavailable)
      #expect(futureSchemaUI.unavailableTitleText == "Update required")
      #expect(futureSchemaUI.uploadSpeedText == "—")

      // 4. Fresh connected snapshot expires in-place at updatedAt + staleAfterSeconds.
      let profile = ServerProfile(name: "PT Live", host: "10.0.0.4", port: 9091)
      let errorTorrent = Torrent(
        id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
        transmissionID: 1,
        name: "Ubuntu.ISO",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 2_000,
        uploadRatio: 1.0,
        uploadedEver: 1_000_000,
        downloadedEver: 1_000_000,
        eta: -1,
        error: 2,
        errorString: "Tracker error",
        downloadDir: "/downloads",
        addedDate: 1_732_500_000,
        isPrivate: true
      )
      let fresh = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: SessionStats(
          activeTorrentCount: 1,
          downloadSpeed: 500,
          pausedTorrentCount: 0,
          torrentCount: 1,
          uploadSpeed: 2_000
        ),
        sessionConfig: SessionConfig(
          dhtEnabled: false,
          pexEnabled: false,
          lpdEnabled: false,
          altSpeedEnabled: true
        ),
        torrents: [errorTorrent],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now
      )
      try store.save(fresh)
      let liveTimeline = provider.makeTimeline(at: now)
      #expect(liveTimeline.entries.count == 2)
      let expectedExpiry = now.addingTimeInterval(300)
      #expect(
        String(describing: liveTimeline.policy)
          == String(describing: TimelineReloadPolicy.after(expectedExpiry))
      )
      let liveUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: liveTimeline.entries[0]).presentation
      }
      let expiredUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: liveTimeline.entries[1]).presentation
      }
      #expect(liveUI.badgeState == .safe)
      #expect(liveUI.statusBadgeLabel == "PT Safe")
      let dateStyle = Date.FormatStyle(date: .numeric, time: .shortened)
        .locale(Locale(identifier: "en"))
      #expect(liveUI.lastUpdatedText == "Updated \(now.formatted(dateStyle))")
      #expect(expiredUI.isStale)
      #expect(expiredUI.badgeState == .stale)
      #expect(expiredUI.statusBadgeLabel == "Stale")
      #expect(expiredUI.lastUpdatedText == liveUI.lastUpdatedText)
      #expect(expiredUI.uploadSpeedText == "—")
      #expect(expiredUI.downloadSpeedText == "—")
      #expect(expiredUI.turtleBadgeLabel == nil)
      #expect(expiredUI.errorPillAccessibilityLabel == nil)
      #expect(expiredUI.deepLinkURL == URL(string: "purept://open"))

      // 5. 24h-old connected snapshot must never show PT Safe.
      let oldConnected = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: SessionStats(
          activeTorrentCount: 1,
          downloadSpeed: 500,
          pausedTorrentCount: 0,
          torrentCount: 1,
          uploadSpeed: 2_000
        ),
        sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now.addingTimeInterval(-86_400)
      )
      try store.save(oldConnected)
      let oldTimeline = provider.makeTimeline(at: now)
      #expect(oldTimeline.entries.count == 1)
      let oldUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: oldTimeline.entries[0]).presentation
      }
      let oldEs = L10n.withLanguageMode(.spanish) {
        PurePTStatusWidgetView(entry: oldTimeline.entries[0]).presentation
      }
      let oldZh = L10n.withLanguageMode(.simplifiedChinese) {
        PurePTStatusWidgetView(entry: oldTimeline.entries[0]).presentation
      }
      #expect(oldUI.isStale)
      #expect(oldUI.badgeState == .stale)
      #expect(oldUI.statusBadgeLabel == "Stale")
      #expect(oldUI.lastUpdatedText == "Updated \(oldConnected.updatedAt.formatted(dateStyle))")
      #expect(oldUI.uploadSpeedText == "—")
      #expect(oldEs.statusBadgeLabel != oldUI.statusBadgeLabel)
      #expect(oldZh.statusBadgeLabel != oldUI.statusBadgeLabel)

      // 6. Future-skewed snapshot fails closed to stale with unknown update time;
      // slight future skew expires monotonically at updatedAt + staleAfter without flickering.
      let slightFutureSnapshot = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: nil,
        sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now.addingTimeInterval(30)
      )
      try store.save(slightFutureSnapshot)
      let slightFutureTimeline = provider.makeTimeline(at: now)
      #expect(slightFutureTimeline.entries.count == 2)
      let slightExpiry = slightFutureTimeline.entries[1].date
      #expect(slightExpiry == now.addingTimeInterval(330))
      #expect(slightFutureTimeline.entries[1].state == .stale(slightFutureSnapshot))
      #expect(provider.makeEntry(at: slightExpiry).state == .stale(slightFutureSnapshot))

      let futureSnapshot = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: nil,
        sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: true,
        now: now.addingTimeInterval(120)
      )
      try store.save(futureSnapshot)
      let futureUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: provider.makeEntry(at: now)).presentation
      }
      #expect(futureUI.isStale)
      #expect(futureUI.badgeState == .stale)
      #expect(futureUI.lastUpdatedText == "Updated —")

      // A fresh provider must not revive a rejected file when the clock catches up.
      let reloaded = PurePTStatusTimelineProvider(snapshotStore: store)
      let later = now.addingTimeInterval(300)
      let rejected = try #require(reloaded.makeTimeline(at: later).entries.first)
      #expect(PurePTWidgetPresentation(entry: rejected).badgeState == .stale)
      // An atomic replacement is new evidence, even with identical bytes.
      try store.save(futureSnapshot)
      #expect(reloaded.makeEntry(at: later).state == .live(futureSnapshot))

      // 7. Disconnected snapshots (fresh -> scheduled stale, and already stale).
      let freshOffline = WidgetStatusSnapshot.build(
        profile: profile,
        sessionStats: nil,
        sessionConfig: nil,
        torrents: [],
        hitAndRunPolicy: HitAndRunPolicy(),
        isConnected: false,
        connectionError: "Timeout https://tracker.example.org/announce?passkey=secret999",
        now: now
      )
      try store.save(freshOffline)
      let offlineTimeline = provider.makeTimeline(at: now)
      #expect(offlineTimeline.entries.count == 2)
      let freshOfflineUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: offlineTimeline.entries[0]).presentation
      }
      let staleOfflineUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: offlineTimeline.entries[1]).presentation
      }
      #expect(freshOfflineUI.isOffline)
      #expect(!freshOfflineUI.isStale)
      #expect(freshOfflineUI.statusBadgeLabel == "Disconnected")
      #expect(!freshOfflineUI.offlineDetailText.contains("secret999"))
      #expect(staleOfflineUI.isOffline)
      #expect(staleOfflineUI.isStale)
      #expect(staleOfflineUI.statusBadgeLabel == "Offline · Stale")
      #expect(staleOfflineUI.lastUpdatedText == liveUI.lastUpdatedText)
      #expect(!staleOfflineUI.offlineDetailText.contains("secret999"))
    }

    @Test("Quiet connected daemon emits widget heartbeat to stay fresh until publisher stops")
    @MainActor
    func testIssue170QuietDaemonHeartbeatAndExpiry() async throws {
      let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue170-heartbeat")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("purept-issue170-hb-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("widget.json"))
      let reloader = RecordingWidgetReloader()
      let clock = Issue170MutableClock(Date(timeIntervalSince1970: 1_760_000_000))
      let transport = Issue153WidgetMockTransport()

      let state = AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        nowProvider: { clock.now },
        widgetSnapshotStore: store,
        widgetCenterReloader: reloader
      )
      let provider = PurePTStatusTimelineProvider(snapshotStore: store)

      let start = clock.now
      await state.refresh(forceSessionFetch: true, forceFullSync: true)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 1)
      #expect(try store.loadStrict()?.updatedAt == start)

      // Quiet poll at +30s (unchanged stats/config/torrents): no unnecessary write or reload.
      clock.advance(by: 30)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 1)
      #expect(try store.loadStrict()?.updatedAt == start)

      // Quiet poll at +60s: heartbeat updates updatedAt so the daemon stays distinguishable
      // from a stopped publisher.
      clock.advance(by: 30)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      await state.flushWidgetSnapshotWritesForTesting()
      let heartbeatTime = clock.now
      #expect(reloader.reloadCount == 2)
      #expect(try store.loadStrict()?.updatedAt == heartbeatTime)

      // At +320s (>5m after initial publish, <5m after heartbeat), still live PT Safe.
      let stillFreshUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(entry: provider.makeEntry(at: start.addingTimeInterval(320)))
          .presentation
      }
      #expect(stillFreshUI.badgeState == .safe)
      #expect(stillFreshUI.statusBadgeLabel == "PT Safe")

      // After publisher stops, the snapshot expires at heartbeatTime + 300s.
      let expiredUI = L10n.withLanguageMode(.english) {
        PurePTStatusWidgetView(
          entry: provider.makeEntry(at: heartbeatTime.addingTimeInterval(300))
        ).presentation
      }
      #expect(expiredUI.isStale)
      #expect(expiredUI.badgeState == .stale)
      #expect(expiredUI.statusBadgeLabel == "Stale")

      // If polling continues, the next heartbeat must notice an external settings change
      // even before the normal eighth-poll session fetch.
      state.ptSafeModeEnabled = false
      clock.advance(by: 30)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 2)
      transport.setState(dhtEnabled: true)
      clock.advance(by: 30)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      let updated = try #require(try store.loadStrict())
      #expect(updated.updatedAt == clock.now)
      #expect(updated.unsafeProtocols == ["DHT"])
      let updatedUI = PurePTWidgetPresentation(entry: provider.makeEntry(at: clock.now))
      #expect(updatedUI.badgeState == .unsafe)
    }

    @Test("Speed writes cannot renew a cached PT Safe badge or defer the session check")
    @MainActor
    func testIssue170ActiveDaemonSafetyExpiry() async throws {
      let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue170-active")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("purept-issue170-active-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }
      let store = WidgetSnapshotStore(fileURL: tempDir.appendingPathComponent("widget.json"))
      let start = Date(timeIntervalSince1970: 1_760_000_000)
      let clock = Issue170MutableClock(start)
      let transport = Issue153WidgetMockTransport()
      let state = AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        nowProvider: { clock.now },
        widgetSnapshotStore: store
      )
      state.ptSafeModeEnabled = false
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(try store.loadStrict()?.isPTSafe == true)

      transport.setState(dhtEnabled: true, uploadSpeed: 2048)
      clock.advance(by: 30)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(try store.loadStrict()?.uploadSpeedBytesPerSecond == 2048)
      let provider = PurePTStatusTimelineProvider(snapshotStore: store)
      let timeline = provider.makeTimeline(at: clock.now)
      #expect(timeline.entries.last?.date == start.addingTimeInterval(300))

      transport.setState(uploadSpeed: 4096)
      clock.advance(by: 30)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(try store.loadStrict()?.unsafeProtocols == ["DHT"])

      // A settings-only shortcut while polling is paused cannot revive old transfer data.
      clock.advance(by: 301)
      state.applyExternalSessionConfig(
        SessionConfig(
          dhtEnabled: false, pexEnabled: false, lpdEnabled: false, altSpeedEnabled: true)
      )
      await state.flushWidgetSnapshotWritesForTesting()
      let paused = PurePTWidgetPresentation(entry: provider.makeEntry(at: clock.now))
      #expect(paused.isStale)
      #expect(paused.uploadSpeedText == "—")
      transport.setState(dhtEnabled: false, altSpeedEnabled: true)
      await state.refresh()
      await state.flushWidgetSnapshotWritesForTesting()
      let resumed = PurePTWidgetPresentation(entry: provider.makeEntry(at: clock.now))
      #expect(resumed.badgeState == .safe)
    }

    @Test("Failed widget snapshot save clears signature and retries after backoff")
    @MainActor
    func testIssue170WidgetSnapshotFailureClearsSignatureAndRetries() async throws {
      let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue170-retry")
      defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("purept-issue170-retry-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      // Place a directory at the snapshot path so atomic rename fails with EISDIR.
      let snapshotURL = tempDir.appendingPathComponent("widget.json")
      try FileManager.default.createDirectory(at: snapshotURL, withIntermediateDirectories: true)

      let store = WidgetSnapshotStore(fileURL: snapshotURL)
      let reloader = RecordingWidgetReloader()
      let clock = Issue170MutableClock(Date(timeIntervalSince1970: 1_760_000_000))
      let transport = Issue153WidgetMockTransport()

      let state = AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        nowProvider: { clock.now },
        widgetSnapshotStore: store,
        widgetCenterReloader: reloader
      )

      await state.refresh(forceSessionFetch: true, forceFullSync: true)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 0)
      #expect(state.lastWidgetSnapshotSignature == nil)
      #expect(state.lastWidgetSnapshotFailureAt == clock.now)

      // Replace blocking directory with a writable path; retry must stay suppressed before 15s.
      try FileManager.default.removeItem(at: snapshotURL)
      clock.advance(by: 5)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 0)
      #expect(try store.loadStrict() == nil)

      // After failure retry backoff (15s), quiet poll retries and persists the snapshot.
      clock.advance(by: 10)
      await state.refresh(forceSessionFetch: false, forceFullSync: false)
      await state.flushWidgetSnapshotWritesForTesting()
      let recovered = try #require(try store.loadStrict())
      #expect(recovered.updatedAt == clock.now)
      #expect(reloader.reloadCount == 1)
      #expect(state.lastWidgetSnapshotFailureAt == nil)
      #expect(state.lastWidgetSnapshotSignature != nil)

      // Fail a heartbeat, then restore the previous safe file before the retry deadline.
      state.ptSafeModeEnabled = false
      let backup = tempDir.appendingPathComponent("previous.json")
      try FileManager.default.moveItem(at: snapshotURL, to: backup)
      try FileManager.default.createDirectory(at: snapshotURL, withIntermediateDirectories: true)
      clock.advance(by: 60)
      await state.refresh(forceSessionFetch: false)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(state.lastWidgetSnapshotFailureAt == clock.now)
      try FileManager.default.removeItem(at: snapshotURL)
      try FileManager.default.moveItem(at: backup, to: snapshotURL)
      #expect(try store.loadStrict()?.isPTSafe == true)

      // A new safety state must immediately replace the safe badge despite the backoff.
      clock.advance(by: 2)
      transport.setState(dhtEnabled: true)
      await state.refresh(forceSessionFetch: true)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(try store.loadStrict()?.isPTSafe == false)
      #expect(reloader.reloadCount == 2)
      #expect(state.lastWidgetSnapshotFailureAt == nil)

      // Model a slow save already taken by the worker and a disk-only update queued behind it.
      state.publishWidgetSnapshotIfNeeded(forceImmediate: true)
      let inFlight = try #require(state.pendingWidgetSnapshotJob)
      state.pendingWidgetSnapshotJob = nil
      clock.advance(by: 6)
      state.publishWidgetSnapshotIfNeeded(forceImmediate: false)
      #expect(state.pendingWidgetSnapshotJob?.shouldReloadWidget == false)
      state.handleWidgetSnapshotFailure(for: inFlight)
      #expect(state.pendingWidgetSnapshotJob?.shouldReloadWidget == true)
      await state.flushWidgetSnapshotWritesForTesting()
      #expect(reloader.reloadCount == 3)
      #expect(try store.loadStrict()?.updatedAt == inFlight.now)
    }
  #endif
}

private final class Issue170MutableClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  var now: Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      current = current.addingTimeInterval(seconds)
    }
  }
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
