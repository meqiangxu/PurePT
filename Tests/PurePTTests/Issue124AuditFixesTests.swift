import Foundation
import PurePTCore
import Testing

@testable import PurePT

@Suite("Issue #124 Audit Fixes Tests")
struct Issue124AuditFixesTests {
  // MARK: - 1. Localization & %lld Format Strings

  @Test("Remove and Invalid Pushover endpoint keys exist across en, es, and zh-Hans")
  func localizationKeysExist() {
    for mode: AppLanguageMode in [.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        let remove = L10n.string("Remove")
        let invalidPushover = L10n.string("Invalid Pushover endpoint.")
        #expect(!remove.isEmpty)
        #expect(!invalidPushover.isEmpty)
        if mode != .english {
          #expect(remove != "Remove")
          #expect(invalidPushover != "Invalid Pushover endpoint.")
        }
      }
    }
  }

  @Test("Updated RSS %lld format strings format Int64 arguments cleanly across all locales")
  func rssFormatStringsWithInt64() {
    for mode: AppLanguageMode in [.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        let rulesSummary = L10n.format("%lld rules · every %lld min", Int64(3), Int64(15))
        let pollEvery = L10n.format("Poll every %lld minutes", Int64(30))
        let heldNotice = L10n.format(
          "RSS held %lld item(s) until PT Safe Mode is verified.",
          Int64(2)
        )
        let httpError = L10n.format("RSS request failed with HTTP %lld.", Int64(503))

        #expect(rulesSummary.contains("3"))
        #expect(rulesSummary.contains("15"))
        #expect(pollEvery.contains("30"))
        #expect(heldNotice.contains("2"))
        #expect(httpError.contains("503"))
      }
    }
  }

  // MARK: - 2. RSS Privacy, URL Validation, Redirects & Streaming Size

  @Test("RSSFeedParser redacts passkey in fallback title when item title is empty")
  func rssParserRedactsEmptyTitleFallback() throws {
    let enclosureURL =
      "https://tracker.example.org/download.php?id=42&amp;passkey=secret123456"
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Feed</title>
          <item>
            <guid>item-1</guid>
            <enclosure url="\(enclosureURL)" length="1024" type="application/x-bittorrent" />
          </item>
        </channel>
      </rss>
      """
    let parsed = try RSSFeedParser.parse(data: Data(xml.utf8))
    let item = try #require(parsed.items.first)
    #expect(!item.title.contains("secret123456"))
    #expect(item.title.contains("REDACTED"))
  }

  @Test("RSSFeedParser rejects http/https URLs with empty host while allowing magnet URIs")
  func rssParserRejectsEmptyHostURLs() throws {
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Feed</title>
          <item>
            <title>Empty Host HTTP</title>
            <link>http:///path/to/file.torrent</link>
          </item>
          <item>
            <title>Empty Host HTTPS</title>
            <enclosure url="https://" length="1024" type="application/x-bittorrent" />
          </item>
          <item>
            <title>Magnet Item</title>
            <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
          </item>
        </channel>
      </rss>
      """
    let parsed = try RSSFeedParser.parse(data: Data(xml.utf8))
    #expect(parsed.items.count == 3)
    #expect(parsed.items[0].downloadURL == nil)
    #expect(parsed.items[1].downloadURL == nil)
    #expect(
      parsed.items[2].downloadURL
        == "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
    )
  }

  @Test(
    "LiveRSSHTTPTransport.redirectedRequest blocks HTTPS downgrades and invalid hosts"
  )
  func liveRSSRedirectPolicy() throws {
    let httpsOriginal = try #require(URL(string: "https://tracker.example.org/rss.xml"))
    let httpOriginal = try #require(URL(string: "http://tracker.example.org/rss.xml"))

    let httpsTarget = try #require(URL(string: "https://cdn.example.org/rss.xml"))
    let httpTarget = try #require(URL(string: "http://tracker.example.org/rss.xml"))
    let fileTarget = try #require(URL(string: "file:///etc/passwd"))
    let ftpTarget = try #require(URL(string: "ftp://tracker.example.org/rss.xml"))
    let emptyHostTarget = try #require(URL(string: "https:///rss.xml"))

    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpsOriginal,
        proposed: URLRequest(url: httpsTarget)
      ) != nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpOriginal,
        proposed: URLRequest(url: httpsTarget)
      ) != nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpsOriginal,
        proposed: URLRequest(url: httpTarget)
      ) == nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpsOriginal,
        proposed: URLRequest(url: fileTarget)
      ) == nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpsOriginal,
        proposed: URLRequest(url: ftpTarget)
      ) == nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: httpsOriginal,
        proposed: URLRequest(url: emptyHostTarget)
      ) == nil
    )
    #expect(
      LiveRSSHTTPTransport.redirectedRequest(
        original: nil,
        proposed: URLRequest(url: httpsTarget)
      ) == nil
    )
  }

  @Test("RSSFeedFetcher rejects responses exceeding maxBytes")
  func rssFetcherRejectsOversizedResponses() async throws {
    let feedURL = try #require(URL(string: "https://tracker.example.org/rss.xml"))
    let oversizedData = Data(repeating: 0x41, count: RSSFeedParser.maxFeedBytes + 1)
    let transport = Issue124MockRSSTransport { request in
      let response = try #require(
        HTTPURLResponse(
          url: request.url ?? feedURL,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: nil
        )
      )
      return (oversizedData, response)
    }
    let fetcher = RSSFeedFetcher(transport: transport)

    await #expect(throws: RSSFeedStoreError.responseTooLarge(maxBytes: RSSFeedParser.maxFeedBytes))
    {
      _ = try await fetcher.fetchFeed(url: feedURL)
    }
  }

  @Test(
    "Deleted RSS feed skips preview cache and disconnected poll skips PT Safe notice"
  )
  @MainActor
  func rssDeletedFeedAndDisconnectedPoll() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue124-rss")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let enclosureURL = "https://tracker.example.org/1.torrent"
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Feed</title>
          <item>
            <title>Ubuntu.24.04.ISO</title>
            <guid>g1</guid>
            <enclosure url="\(enclosureURL)" length="1024" type="application/x-bittorrent" />
          </item>
        </channel>
      </rss>
      """

    let rssCreds = InMemoryCredentialStore()
    let feedID = UUID()
    let feed = RSSFeed(
      id: feedID,
      name: "Test Feed",
      redactedURLPreview: "https://tracker.example.org/rss.xml",
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [RSSFilterRule(name: "All", includePattern: "Ubuntu")],
      hasCompletedInitialBaseline: true
    )

    let transport = Issue124MockRSSTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: nil
        )
      )
      return (Data(xml.utf8), response)
    }

    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: rssCreds,
      rssHTTPTransport: transport,
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      localFileOpener: NoopLocalFileOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore()
    )

    #expect(appState.saveRSSFeed(feed, rawURL: "https://tracker.example.org/rss.xml"))

    // Disconnected poll: should NOT increment blockedCount or emit PT Safe Mode notice
    let result = await appState.pollRSSFeed(id: feedID)
    #expect(result?.blockedCount == 0)
    #expect(appState.actionNotice == nil)

    // Delete feed and verify testFetchRSSFeed does not repopulate rssPreviewItemsByFeedID
    appState.deleteRSSFeed(id: feedID)
    _ = await appState.testFetchRSSFeed(id: feedID)
    #expect(appState.rssPreviewItemsByFeedID[feedID] == nil)
  }

  // MARK: - 3. Push Notification Engine, Tracker Baseline, Low-Disk & Clamping

  @Test(
    "PushNotificationEventTracker skips initial baseline alerts when grace is 0"
  )
  func trackerBaselineDoesNotEmitWhenGraceIsZero() throws {
    let serverID = UUID()
    var settings = PushNotificationSettings()
    settings.isEnabled = true
    settings.channels = [PushChannelConfig(name: "Hook", kind: .ntfy, isEnabled: true)]
    settings.triggers.notifyOnPersistentTrackerError = true
    settings.triggers.trackerErrorGraceMinutes = 0

    var tracker = PushNotificationEventTracker()
    let brokenTorrent = try Self.makeTorrent(
      id: 1,
      hashString: "h1",
      name: "Movie.mkv",
      lastAnnounceSucceeded: false,
      trackerError: "Connection timed out"
    )
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    let firstEvents = tracker.processTorrentSnapshot(
      [brokenTorrent],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0
    )
    #expect(firstEvents.isEmpty)

    let secondEvents = tracker.processTorrentSnapshot(
      [brokenTorrent],
      serverID: serverID,
      profileName: "Box",
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      settings: settings,
      now: t0.addingTimeInterval(30)
    )
    #expect(secondEvents.contains(where: { $0.eventType == .persistentTrackerError }))
  }

  @Test(
    "recordDiskFreeSpace with empty path uses localized Download Directory instead of __default__")
  func lowDiskSpaceEmptyPathDisplayLocation() {
    var settings = PushNotificationSettings()
    settings.isEnabled = true
    settings.channels = [PushChannelConfig(name: "Hook", kind: .ntfy, isEnabled: true)]
    settings.triggers.notifyOnLowDiskSpace = true
    settings.triggers.lowDiskSpaceThresholdGB = 20

    var tracker = PushNotificationEventTracker()
    let freeSpace = FreeSpaceResult(path: "", sizeBytes: 1_073_741_824, totalSize: nil)
    let event = tracker.recordDiskFreeSpace(
      freeSpace,
      serverID: UUID(),
      profileName: "Box",
      settings: settings,
      now: Date(timeIntervalSince1970: 1_700_000_000)
    )
    #expect(event != nil)
    #expect(event?.body.contains("__default__") == false)
    #expect(event?.body.contains(L10n.string("Download Directory")) == true)
  }

  @Test("PushEventTriggers.lowDiskSpaceThresholdGB clamps invalid values on mutation")
  func lowDiskThresholdClampsOnMutation() {
    var triggers = PushEventTriggers()
    triggers.lowDiskSpaceThresholdGB = 0
    #expect(triggers.lowDiskSpaceThresholdGB == 1)

    triggers.lowDiskSpaceThresholdGB = -5
    #expect(triggers.lowDiskSpaceThresholdGB == 1)

    triggers.lowDiskSpaceThresholdGB = .nan
    #expect(triggers.lowDiskSpaceThresholdGB == 20)

    triggers.lowDiskSpaceThresholdGB = 999_999
    #expect(triggers.lowDiskSpaceThresholdGB == 10_000)
  }

  @Test("PushAdapterBuilder.renderWebhookTemplate performs single-pass substitution")
  func webhookTemplateSinglePass() {
    let raw = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: UUID(),
      serverName: "Box",
      torrentHash: "abc",
      torrentName: "Test",
      trackerHost: "tracker.example.org",
      title: "Check {{body}}",
      subtitle: "Sub",
      body: "SECRET_BODY",
      timestamp: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let redacted = RedactedPushEvent(sanitizing: raw)
    let rendered = PushAdapterBuilder.renderWebhookTemplate(
      "{\"title\":\"{{title}}\",\"body\":\"{{body}}\"}",
      event: redacted
    )
    #expect(rendered == "{\"title\":\"Check {{body}}\",\"body\":\"SECRET_BODY\"}")
  }

  // MARK: - 4. SensitiveTextRedactor & AppState Hot-Swap Guard

  @Test("SensitiveTextRedactor redacts path-based passkeys inside purept://add?url= queries")
  func redactsPurePTDeepLinkPathPasskey() {
    let input =
      "purept://add?url=https://tracker.example/download/0123456789abcdef0123456789abcdef/1.torrent"
    let redacted = SensitiveTextRedactor.redactSensitiveText(input)
    #expect(!redacted.contains("0123456789abcdef0123456789abcdef"))
    #expect(redacted.contains("REDACTED"))
  }

  @Test("enqueueTorrentFileURLs does not clobber active pendingAddTorrentPrefill")
  @MainActor
  func enqueueTorrentDoesNotClobberURLPrefill() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue124-hotswap")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: InMemoryCredentialStore(),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      localFileOpener: NoopLocalFileOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore()
    )

    let prefill = AddTorrentURLPrefill(
      sourceURL: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
      downloadDir: "/downloads/pt",
      labels: ["movies"],
      startPaused: true
    )
    let deepLink =
      "purept://add?url=magnet%3A%3Fxt%3Durn%3Abtih%3A"
      + "0123456789abcdef0123456789abcdef01234567&dir=%2Fdownloads%2Fpt&labels=movies&paused=1"
    appState.handleIncomingURLs([
      try #require(URL(string: deepLink))
    ])
    #expect(appState.isAddTorrentSheetPresented)
    #expect(appState.pendingAddTorrentPrefill?.sourceURL == prefill.sourceURL)

    let torrentURL = URL(fileURLWithPath: "/tmp/test-issue124.torrent")
    appState.handleIncomingURLs([torrentURL])
    #expect(appState.pendingAddTorrentPrefill?.sourceURL == prefill.sourceURL)
    #expect(appState.queuedAddTorrentCount == 1)
  }

  // MARK: - 5. TransferHistoryStore Corrupt Backup & Session-Stats Miss Guard

  @Test("FileTransferHistoryStore backs up corrupt archive before overwriting")
  func fileTransferHistoryBacksUpCorruptArchive() throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue124-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let archiveURL = tempDir.appendingPathComponent("transfer-history-v1.json")
    try Data("{corrupt json".utf8).write(to: archiveURL)

    let store = FileTransferHistoryStore(fileURL: archiveURL, minPersistInterval: 0)
    let snapshot = SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(uploadedBytes: 500, downloadedBytes: 100),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 1000,
      totalLoadedSizeBytes: 1000,
      totalLoadedUploadedBytes: 500,
      totalLoadedDownloadedBytes: 100,
      trackerBreakdown: []
    )
    _ = store.record(analytics: snapshot, for: UUID(), at: Date())
    store.flush()

    let files = try FileManager.default.contentsOfDirectory(
      at: tempDir,
      includingPropertiesForKeys: nil
    )
    let backupFiles = files.filter { $0.lastPathComponent.contains(".corrupt-") }
    #expect(backupFiles.count == 1)
    #expect(FileManager.default.fileExists(atPath: archiveURL.path))
  }

  @Test("ServerTransferHistory does not drop cumulative counters on transient session-stats miss")
  func serverTransferHistorySessionStatsMissGuard() {
    var history = ServerTransferHistory.empty
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    let withCumulative = SeedingAnalyticsSnapshot(
      cumulative: UsageSummaryMetrics(uploadedBytes: 10_000, downloadedBytes: 5_000),
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 1_000,
      totalLoadedSizeBytes: 1_000,
      totalLoadedUploadedBytes: 2_000,
      totalLoadedDownloadedBytes: 1_000,
      trackerBreakdown: []
    )
    history.record(analytics: withCumulative, at: t0)

    let transientMiss = SeedingAnalyticsSnapshot(
      cumulative: nil,
      currentSession: nil,
      liveUploadSpeed: 0,
      liveDownloadSpeed: 0,
      totalTorrentCount: 1,
      activeTorrentCount: 1,
      seedingTorrentCount: 1,
      pausedTorrentCount: 0,
      totalSeedingFootprintBytes: 1_000,
      totalLoadedSizeBytes: 1_000,
      totalLoadedUploadedBytes: 2_000,
      totalLoadedDownloadedBytes: 1_000,
      trackerBreakdown: []
    )
    history.record(analytics: transientMiss, at: t0.addingTimeInterval(60))

    #expect(history.hourlySnapshots.last?.uploadedBytes == 10_000)
    #expect(history.hourlySnapshots.last?.downloadedBytes == 5_000)
  }

  // MARK: - Helpers

  private static func makeTorrent(
    id: Int,
    hashString: String,
    name: String,
    lastAnnounceSucceeded: Bool,
    trackerError: String
  ) throws -> Torrent {
    let json = """
      {
        "id": \(id),
        "hashString": "\(hashString)",
        "name": "\(name)",
        "status": 6,
        "percentDone": 1.0,
        "totalSize": 1073741824,
        "sizeWhenDone": 1073741824,
        "leftUntilDone": 0,
        "downloadedEver": 1073741824,
        "uploadedEver": 0,
        "secondsSeeding": 0,
        "rateDownload": 0,
        "rateUpload": 0,
        "uploadRatio": 0,
        "addedDate": 1700000000,
        "doneDate": 1700000100,
        "error": 0,
        "errorString": "",
        "isPrivate": true,
        "trackers": [{"id": 1, "announce": "https://tracker.example.org/announce"}],
        "trackerStats": [{
          "id": 1,
          "announce": "https://tracker.example.org/announce",
          "host": "tracker.example.org",
          "hasAnnounced": true,
          "lastAnnounceSucceeded": \(lastAnnounceSucceeded),
          "lastAnnounceResult": "\(trackerError)"
        }],
        "labels": []
      }
      """
    return try JSONDecoder().decode(Torrent.self, from: Data(json.utf8))
  }
}

private final class Issue124MockRSSTransport: RSSHTTPTransport, @unchecked Sendable {
  let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}
