import Foundation
import PurePTCore
import Testing

@Suite("Issue #153 WidgetKit, App Group & Build Metadata Tests")
struct Issue153WidgetAndPackagingTests {
  @Test("PurePTStore resolves App Group identifier across env, entitlements, plist, and default")
  func testResolveAppGroupIdentifierPrecedenceAndSanitization() {
    let fromEnv = PurePTStore.resolveAppGroupIdentifier(
      environment: [PurePTStore.appGroupEnvKey: "  group.com.custom.override  "],
      infoDictionary: [PurePTStore.infoPlistAppGroupKey: "PLIST123.group.com.purept.shared"],
      entitledGroups: ["ENT123.group.com.purept.shared"]
    )
    #expect(fromEnv == "group.com.custom.override")

    let fromEntitlements = PurePTStore.resolveAppGroupIdentifier(
      environment: [PurePTStore.appGroupEnvKey: "$(TeamIdentifierPrefix)group.com.purept.shared"],
      infoDictionary: [PurePTStore.infoPlistAppGroupKey: "PLIST123.group.com.purept.shared"],
      entitledGroups: [
        "$(TeamIdentifierPrefix)group.com.purept.shared",
        "ABC123DEF4.group.com.purept.shared",
      ]
    )
    #expect(fromEntitlements == "ABC123DEF4.group.com.purept.shared")

    let fromInfoPlist = PurePTStore.resolveAppGroupIdentifier(
      environment: [:],
      infoDictionary: [PurePTStore.infoPlistAppGroupKey: "PLIST123.group.com.purept.shared"],
      entitledGroups: ["$(TeamIdentifierPrefix)group.com.purept.shared"]
    )
    #expect(fromInfoPlist == "PLIST123.group.com.purept.shared")

    let fallback = PurePTStore.resolveAppGroupIdentifier(
      environment: [PurePTStore.appGroupEnvKey: ""],
      infoDictionary: [
        PurePTStore.infoPlistAppGroupKey: "$(TeamIdentifierPrefix)group.com.purept.shared"
      ],
      entitledGroups: []
    )
    #expect(fallback == PurePTStore.sharedAppGroupIdentifier)
  }

  @Test("WidgetSnapshotStore rejects unresolved placeholders and persists round-trips cleanly")
  func testWidgetSnapshotStoreRejectsPlaceholdersAndRoundTrips() throws {
    #expect(WidgetSnapshotStore.resolvedAppGroupContainerURL(appGroupIdentifier: "") == nil)
    #expect(
      WidgetSnapshotStore.resolvedAppGroupContainerURL(
        appGroupIdentifier: "$(TeamIdentifierPrefix)group.com.purept.shared"
      ) == nil
    )

    let fallbackURL = WidgetSnapshotStore.defaultFileURL(
      appGroupIdentifier: "$(TeamIdentifierPrefix)group.com.purept.shared"
    )
    #expect(!fallbackURL.path.contains("$("))
    #expect(fallbackURL.lastPathComponent == WidgetSnapshotStore.defaultFileName)

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue153-widget-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = WidgetSnapshotStore(
      fileURL: tempDir.appendingPathComponent(WidgetSnapshotStore.defaultFileName)
    )
    let profile = ServerProfile(name: "Seedbox Alpha", host: "10.0.0.5", port: 9091)
    let snapshot = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: SessionStats(
        activeTorrentCount: 2,
        downloadSpeed: 512_000,
        pausedTorrentCount: 1,
        torrentCount: 3,
        uploadSpeed: 1_024_000
      ),
      sessionConfig: SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false),
      torrents: [],
      hitAndRunPolicy: HitAndRunPolicy(),
      isConnected: true,
      now: Date(timeIntervalSince1970: 1_750_000_000)
    )
    try store.save(snapshot)
    let loaded = try #require(try store.loadStrict())
    #expect(loaded == snapshot)
  }

  @Test("WidgetStatusSnapshot clears stale metrics and torrent errors when disconnected")
  func testWidgetStatusSnapshotClearsStaleMetricsWhenDisconnected() throws {
    let profile = ServerProfile(name: "PT Box", host: "10.0.0.8", port: 9091)
    let stats = SessionStats(
      activeTorrentCount: 2,
      downloadSpeed: 2_000_000,
      pausedTorrentCount: 1,
      torrentCount: 3,
      uploadSpeed: 5_000_000
    )
    let unsafeConfig = SessionConfig(
      dhtEnabled: true,
      pexEnabled: true,
      lpdEnabled: true,
      altSpeedEnabled: true
    )
    let tracker = TrackerStat(
      id: 0,
      announce: "https://tracker.example.com/announce?passkey=secret123",
      host: "https://tracker.example.com:443",
      lastAnnounceSucceeded: false,
      lastAnnounceResult: "Tracker error https://tracker.example.com/announce?passkey=secret123"
    )
    let errorTorrent = Torrent(
      id: TorrentID("0123456789abcdef0123456789abcdef01234567"),
      transmissionID: 1,
      name: "Debian.ISO",
      status: .seed,
      percentDone: 1.0,
      totalSize: 4_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 1_024,
      uploadRatio: 0.25,
      uploadedEver: 1_000_000_000,
      downloadedEver: 4_000_000_000,
      eta: -1,
      error: 2,
      errorString: "Rejected https://tracker.example.com/announce?passkey=secret123",
      downloadDir: "/downloads",
      addedDate: 1_732_500_000,
      trackerStats: [tracker],
      isPrivate: true,
      secondsSeeding: 3_600,
      doneDate: 1_732_505_000
    )
    let now = Date(timeIntervalSince1970: 1_750_000_000)

    let disconnectedWithError = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: stats,
      sessionConfig: unsafeConfig,
      torrents: [errorTorrent],
      hitAndRunPolicy: HitAndRunPolicy(),
      isConnected: false,
      connectionError: "Timed out hitting https://tracker.example.com/announce?passkey=secret456",
      now: now
    )
    #expect(!disconnectedWithError.isConnected)
    #expect(!disconnectedWithError.isTurtleModeEnabled)
    #expect(disconnectedWithError.unsafeProtocols.isEmpty)
    #expect(disconnectedWithError.activeTorrentCount == 0)
    #expect(disconnectedWithError.seedingTorrentCount == 0)
    #expect(disconnectedWithError.pausedTorrentCount == 0)
    #expect(disconnectedWithError.totalTorrentCount == 0)
    #expect(disconnectedWithError.errorTorrentCount == 0)
    #expect(disconnectedWithError.protectedHitAndRunCount == 0)
    #expect(disconnectedWithError.topHitAndRunTimers.isEmpty)
    let summary = try #require(disconnectedWithError.redactedErrorSummary)
    #expect(!summary.contains("secret123"))
    #expect(!summary.contains("secret456"))

    let disconnectedWithoutError = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: stats,
      sessionConfig: unsafeConfig,
      torrents: [errorTorrent],
      hitAndRunPolicy: HitAndRunPolicy(),
      isConnected: false,
      connectionError: nil,
      now: now
    )
    #expect(disconnectedWithoutError.redactedErrorSummary == nil)
    #expect(disconnectedWithoutError.errorTorrentCount == 0)

    let connected = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: stats,
      sessionConfig: unsafeConfig,
      torrents: [errorTorrent],
      hitAndRunPolicy: HitAndRunPolicy(),
      isConnected: true,
      now: now
    )
    #expect(connected.isConnected)
    #expect(!connected.isPTSafe)
    #expect(connected.unsafeProtocols == ["DHT", "PEX", "LPD"])
    #expect(connected.isTurtleModeEnabled)
    #expect(connected.activeTorrentCount == 2)
    #expect(connected.seedingTorrentCount == 1)
    #expect(connected.pausedTorrentCount == 1)
    #expect(connected.errorTorrentCount == 1)
    #expect(connected.totalTorrentCount == 3)
    #expect(connected.protectedHitAndRunCount == 1)
    #expect(connected.topHitAndRunTimers.count == 1)
    let connectedSummary = try #require(connected.redactedErrorSummary)
    #expect(!connectedSummary.contains("secret123"))
  }

  @Test("PurePTBuildInfo aligns MCP, CLI versions, and WidgetKit kind identifier")
  func testBuildVersionAndWidgetKindAlignment() {
    let defaultVersion = PurePTBuildInfo.defaultVersion
    #expect(!defaultVersion.hasPrefix("v"))
    #expect(!defaultVersion.hasPrefix("V"))
    #expect(SemanticVersion(defaultVersion) != nil)
    #expect(PurePTBuildInfo.version == defaultVersion)
    #expect(PurePTMCPServer.serverVersion == PurePTBuildInfo.version)
    #expect(PurePTCLIRunner.cliVersion == PurePTBuildInfo.version)
    #expect(WidgetStatusSnapshot.widgetKind == "com.purept.app.status-widget")
  }

  @Test("PurePTBuildInfo resolves trusted bundle versions including prereleases and falls back")
  func testBuildVersionResolutionAndPrereleases() {
    let fallback = PurePTBuildInfo.defaultVersion

    for bundleID in PurePTBuildInfo.knownBundleIdentifiers {
      for version in ["2.1.0", "2.1.0-rc.1", "2.1.0-alpha.1", "0.0.0-dev", "3.0.0-beta.0"] {
        let resolved = PurePTBuildInfo.resolveVersion(
          bundleIdentifier: bundleID,
          infoDictionary: ["CFBundleShortVersionString": version]
        )
        #expect(resolved == version)
      }
      let trimmed = PurePTBuildInfo.resolveVersion(
        bundleIdentifier: bundleID,
        infoDictionary: ["CFBundleShortVersionString": "  2.2.0-rc.2\n"]
      )
      #expect(trimmed == "2.2.0-rc.2")
    }

    for untrustedID in [nil, "", "com.apple.dt.xctest.tool", "com.example.other"] as [String?] {
      let resolved = PurePTBuildInfo.resolveVersion(
        bundleIdentifier: untrustedID,
        infoDictionary: ["CFBundleShortVersionString": "9.9.9-rc.1"]
      )
      #expect(resolved == fallback)
    }

    let invalidVersions: [Any?] = [
      nil,
      "",
      "   ",
      "not-a-version",
      "1.5",
      "1.5-rc.1",
      "1.5+build.1",
      "v2.1.0",
      "V2.1.0-rc.1",
      "02.1.0",
      "2.01.0",
      "2.1.00",
      "2.1.0-rc.01",
      "2.1.0-alpha..1",
      "2.1.0-",
      42,
    ]
    for raw in invalidVersions {
      var info: [String: Any] = [:]
      if let raw {
        info["CFBundleShortVersionString"] = raw
      }
      let resolved = PurePTBuildInfo.resolveVersion(
        bundleIdentifier: "com.purept.app.cli",
        infoDictionary: info
      )
      #expect(resolved == fallback)
    }
  }

  @Test("L10n treats .app and .appex bundles with translations as localized app bundles")
  func testLocalizationRecognizesAppexBundle() {
    let appURL = URL(fileURLWithPath: "/Applications/PurePT.app")
    let appexURL = URL(
      fileURLWithPath: "/Applications/PurePT.app/Contents/PlugIns/PurePTWidgetExtension.appex"
    )
    let cliURL = URL(fileURLWithPath: "/usr/local/bin/purept")
    let fullLocales = ["en", "es", "zh-Hans"]

    let isAppLocalized = L10n.isLocalizedBundle(url: appURL, localizations: fullLocales)
    let isAppexLocalized = L10n.isLocalizedBundle(url: appexURL, localizations: fullLocales)
    #expect(isAppLocalized)
    #expect(isAppexLocalized)
    #expect(!L10n.isLocalizedBundle(url: appexURL, localizations: ["en"]))
    #expect(!L10n.isLocalizedBundle(url: cliURL, localizations: fullLocales))

    let runtime = LocalizationRuntime(systemLocaleResolver: { "zh-Hans" })
    #expect(
      runtime.resolvedLocale(
        isLocalizedAppBundle: isAppexLocalized,
        preferredLocalizations: ["zh-Hans"]
      ) == "zh-Hans"
    )
    #expect(
      runtime.string(
        "PT Safe",
        isLocalizedAppBundle: isAppexLocalized,
        preferredLocalizations: ["zh-Hans"]
      ) == "PT 合规保护"
    )
    #expect(
      runtime.string(
        "PT Safe",
        isLocalizedAppBundle: false,
        preferredLocalizations: ["zh-Hans"]
      ) == "PT Safe"
    )
  }
}
