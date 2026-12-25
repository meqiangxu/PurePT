import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class MockRSSHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var recordedURLs: [URL] = []
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var requestedURLs: [URL] {
    lock.withLock { recordedURLs }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let url = request.url {
      lock.withLock { recordedURLs.append(url) }
    }
    return try await handler(request)
  }
}

private final class MockRSSRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var recordedMethods: [String] = []
  private var recordedPayloads: [[String: Any]] = []
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var methods: [String] {
    lock.withLock { recordedMethods }
  }

  var payloads: [[String: Any]] {
    lock.withLock { recordedPayloads }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      lock.withLock {
        recordedMethods.append(json["method"] as? String ?? "")
        recordedPayloads.append(json)
      }
    }
    return try await handler(request)
  }
}

private final class MockRSSNotificationDeliverer: UserNotificationDelivering, @unchecked Sendable {
  private let lock = NSLock()
  private var delivered: [AppNotificationPayload] = []

  var payloads: [AppNotificationPayload] {
    lock.withLock { delivered }
  }

  func authorizationStatus() async -> NotificationAuthorizationState { .authorized }
  func requestAuthorization() async throws -> Bool { true }
  func deliver(_ payload: AppNotificationPayload) async throws {
    lock.withLock { delivered.append(payload) }
  }
}

@Suite("RSS Watcher", .serialized)
struct RSSWatcherTests {
  private static func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    ) ?? HTTPURLResponse()
  }

  private static func makeMinimalTorrentData(name: String = "Ubuntu.24.04") -> Data {
    let announce = "https://tracker.example.org/announce"
    let info =
      "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
      + "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeSessionJSON(ptSafe: Bool) -> Data {
    let flag = ptSafe ? "false" : "true"
    let json = """
      {
        "result": "success",
        "arguments": {
          "download-dir": "/Volumes/PT/Downloads",
          "dht-enabled": \(flag),
          "pex-enabled": \(flag),
          "lpd-enabled": \(flag),
          "encryption": "required",
          "utp-enabled": true,
          "peer-port": 51413
        }
      }
      """
    return Data(json.utf8)
  }

  @Test("RSSFeedParser parses RSS 2.0 and Atom feeds and rejects unsafe/invalid payloads")
  func testXMLParsingAndHardening() throws {
    let rssXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"
           xmlns:torrent="http://xmlns.ezrss.it/0.1/"
           xmlns:torznab="http://torznab.com/schemas/2015/feed">
        <channel>
          <title>Example PT Feed</title>
          <item>
            <title>Movie.2026.2160p.WEB-DL</title>
            <guid>https://tracker.example.org/details.php?id=101&amp;passkey=secret123</guid>
            <link>https://tracker.example.org/details.php?id=101&amp;passkey=secret123</link>
            <enclosure
              url="https://tracker.example.org/download.php?id=101&amp;passkey=secret123"
              length="0"
              type="application/x-bittorrent" />
            <torznab:attr name="size" value="4294967296" />
            <pubDate>Sun, 13 Dec 2026 12:00:00 +0000</pubDate>
            <category>Movies</category>
          </item>
          <item>
            <title>Show.S01E01.1080p</title>
            <guid>show-1</guid>
            <enclosure
              url="https://tracker.example.org/dl/show-1.torrent"
              length="1073741824"
              type="application/x-bittorrent" />
            <torrent:contentLength>2147483648</torrent:contentLength>
          </item>
        </channel>
      </rss>
      """
    let parsedRSS = try RSSFeedParser.parse(data: Data(rssXML.utf8))
    #expect(parsedRSS.title == "Example PT Feed")
    #expect(parsedRSS.items.count == 2)
    #expect(parsedRSS.items[0].sizeBytes == 4_294_967_296)
    #expect(parsedRSS.items[0].categories == ["Movies"])
    #expect(parsedRSS.items[0].publishedAt != nil)
    #expect(parsedRSS.items[1].sizeBytes == 2_147_483_648)

    let atomXML = """
      <?xml version="1.0" encoding="utf-8"?>
      <feed xmlns="http://www.w3.org/2005/Atom">
        <title>Atom Tracker</title>
        <entry>
          <id>atom-entry-1</id>
          <title>Linux.ISO.2026</title>
          <updated>2026-12-13T10:00:00Z</updated>
          <category term="Linux" />
          <link rel="alternate" href="https://tracker.example.org/item/1" />
          <link
            rel="enclosure"
            type="application/x-bittorrent"
            href="https://tracker.example.org/item/1.torrent"
            length="734003200" />
        </entry>
      </feed>
      """
    let parsedAtom = try RSSFeedParser.parse(data: Data(atomXML.utf8))
    #expect(parsedAtom.title == "Atom Tracker")
    #expect(parsedAtom.items.count == 1)
    #expect(parsedAtom.items[0].downloadURL == "https://tracker.example.org/item/1.torrent")
    #expect(parsedAtom.items[0].sizeBytes == 734_003_200)
    #expect(parsedAtom.items[0].categories == ["Linux"])

    let xxeXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE foo [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
      <rss version="2.0"><channel><item>
        <title>Safe &xxe; Item</title>
        <link>https://example.org/1.torrent</link>
      </item></channel></rss>
      """
    let parsedXXE = try RSSFeedParser.parse(data: Data(xxeXML.utf8))
    #expect(parsedXXE.items.count == 1)
    #expect(!parsedXXE.items[0].title.contains("root:"))

    #expect(throws: RSSFeedParserError.emptyData) {
      _ = try RSSFeedParser.parse(data: Data())
    }
    #expect(throws: RSSFeedParserError.feedTooLarge(maxBytes: 10)) {
      _ = try RSSFeedParser.parse(data: Data(rssXML.utf8), maxBytes: 10)
    }
    #expect(throws: RSSFeedParserError.unsupportedFormat) {
      _ = try RSSFeedParser.parse(data: Data("<html><body>not rss</body></html>".utf8))
    }
  }

  @Test("RSSRuleEngine evaluates keywords, regex, size bounds, and priority order")
  func testRuleEngineMatchingAndValidation() {
    let item = RSSFeedItem(
      title: "Movie.2026.2160p.WEB-DL.H265",
      downloadURL: "https://tracker.example.org/1.torrent",
      sizeBytes: 5 * 1024 * 1024 * 1024
    )

    let keywordRule = RSSFilterRule(
      name: "4K Movies",
      matchMode: .keywords,
      includePattern: "2160p WEB-DL, REMUX",
      excludePattern: "CAM, TS",
      minSizeBytes: 1 * 1024 * 1024 * 1024,
      maxSizeBytes: 20 * 1024 * 1024 * 1024
    )
    #expect(RSSRuleEngine.matches(item: item, rule: keywordRule))

    let caseSensitiveMiss = RSSFilterRule(
      name: "Case Sensitive",
      matchMode: .keywords,
      includePattern: "web-dl",
      caseSensitive: true
    )
    #expect(!RSSRuleEngine.matches(item: item, rule: caseSensitiveMiss))

    let regexRule = RSSFilterRule(
      name: "Regex Match",
      matchMode: .regex,
      includePattern: #"2160p.*H265"#,
      excludePattern: #"\bCAM\b"#
    )
    #expect(RSSRuleEngine.matches(item: item, rule: regexRule))

    let unknownSizeItem = RSSFeedItem(
      title: "Movie.2026.2160p.WEB-DL",
      downloadURL: "https://tracker.example.org/2.torrent",
      sizeBytes: nil
    )
    #expect(!RSSRuleEngine.matches(item: unknownSizeItem, rule: keywordRule))

    let disabledRule = RSSFilterRule(name: "Disabled", isEnabled: false, includePattern: "2160p")
    let winner = RSSRuleEngine.firstMatchingRule(
      for: item, in: [disabledRule, keywordRule, regexRule])
    #expect(winner?.id == keywordRule.id)

    let invalidRegexRule = RSSFilterRule(
      name: "Bad Regex",
      matchMode: .regex,
      includePattern: "[unclosed"
    )
    if case .invalidIncludeRegex = RSSRuleEngine.validateRule(invalidRegexRule) {
      // Expected
    } else {
      Issue.record("Expected invalidIncludeRegex validation error")
    }
    #expect(!RSSRuleEngine.matches(item: item, rule: invalidRegexRule))

    let badSizeRule = RSSFilterRule(
      name: "Bad Size",
      includePattern: "2160p",
      minSizeBytes: 200,
      maxSizeBytes: 100
    )
    #expect(RSSRuleEngine.validateRule(badSizeRule) == .minSizeExceedsMaxSize)

    let emptyCriteriaRule = RSSFilterRule(name: "Empty Criteria")
    #expect(RSSRuleEngine.validateRule(emptyCriteriaRule) == .emptyMatchCriteria)
    #expect(!RSSRuleEngine.matches(item: item, rule: emptyCriteriaRule))
  }

  @Test("RSSFeedStore isolates secret URLs in CredentialStore and dedupe survives passkey rotation")
  @MainActor
  func testKeychainIsolationAndDedupeKeyStability() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-privacy")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let credStore = InMemoryCredentialStore()
    let store = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credStore
    )

    let feedID = UUID()
    let secretURL =
      "https://tracker.example.org/rss.php?passkey=supersecret999&rsskey=rk888&dlkey=dk777&cat=1"
    let preview = try store.saveFeedURL(secretURL, for: feedID)
    #expect(!preview.contains("supersecret999"))
    #expect(!preview.contains("rk888"))
    #expect(!preview.contains("dk777"))
    #expect(preview.contains("cat=1"))

    var feed = RSSFeed(id: feedID, name: "My PT", redactedURLPreview: preview)
    for i in 0..<(RSSFeed.maxSeenItemKeys + 50) {
      feed.recordSeenKey("key-\(i)")
    }
    #expect(feed.seenItemKeys.count == RSSFeed.maxSeenItemKeys)
    #expect(!feed.seenItemKeys.contains("key-0"))

    try store.saveFeeds([feed])
    let serialized = defaults.data(forKey: "PurePT.rssFeeds") ?? Data()
    let serializedString = String(data: serialized, encoding: .utf8) ?? ""
    #expect(!serializedString.contains("supersecret999"))
    #expect(!serializedString.contains("rk888"))
    #expect(!serializedString.contains("dk777"))

    // Tolerant decoding of partial/legacy JSON with unknown keys and unknown matchMode
    let partialJSON = """
      [
        {
          "name": "Legacy Feed",
          "unknownField": 123,
          "rules": [
            {
              "name": "Legacy Rule",
              "matchMode": "future_mode",
              "includePattern": "2160p"
            }
          ]
        }
      ]
      """
    defaults.set(Data(partialJSON.utf8), forKey: "PurePT.rssFeeds.tolerant")
    let tolerantStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds.tolerant",
      credentialStore: credStore
    )
    let tolerantResult = tolerantStore.loadFeedsResult()
    #expect(tolerantResult.loadErrorMessage == nil)
    #expect(tolerantResult.feeds.count == 1)
    #expect(tolerantResult.feeds[0].rules[0].matchMode == .keywords)

    // Corrupt top-level JSON surfaces loadErrorMessage instead of silently wiping
    defaults.set(Data("not-json".utf8), forKey: "PurePT.rssFeeds.corrupt")
    let corruptStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds.corrupt",
      credentialStore: credStore
    )
    let corruptResult = corruptStore.loadFeedsResult()
    #expect(corruptResult.feeds.isEmpty)
    #expect(corruptResult.loadErrorMessage != nil)

    let keyA = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example.org/details.php?id=42&passkey=oldpasskey111",
      downloadURL: nil,
      link: nil,
      title: "Release"
    )
    let keyB = RSSFeedItem.makeDedupeKey(
      guid: "https://tracker.example.org/details.php?id=42&passkey=newpasskey222",
      downloadURL: nil,
      link: nil,
      title: "Release"
    )
    #expect(keyA == keyB)

    let failingLoadCredStore = InMemoryCredentialStore(
      initialPasswords: [feedID: secretURL],
      forcedLoadError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let localhostURL = try #require(URL(string: "http://localhost"))
    let appState = AppState(
      transport: MockRSSRPCTransport { _ in
        (Self.makeSessionJSON(ptSafe: true), Self.makeHTTPResponse(url: localhostURL))
      },
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: failingLoadCredStore
    )
    var editedFeed = appState.rssFeeds[0]
    editedFeed.name = "Renamed PT"
    #expect(appState.saveRSSFeed(editedFeed, rawURL: nil))
    #expect(appState.rssFeeds[0].name == "Renamed PT")

    appState.deleteRSSFeed(id: feedID)
    #expect(appState.rssFeeds.isEmpty)
  }

  @Test("AppState RSS poll auto-adds .torrent & magnet, enforces PT Safe Mode, and notifies safely")
  @MainActor
  func testEndToEndRSSPollPTSafeModeAndNotifications() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-e2e")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let torrentBytes = Self.makeMinimalTorrentData(name: "Debian.13.ISO")

    final class ModeBox: @unchecked Sendable {
      var ptSafe = true
      var returnHTMLForTorrent = false
      var includeSecondBatch = false
    }
    let modeBox = ModeBox()

    let rssXMLBatch2 = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>PT Feed</title>
          <item>
            <title>Backlog.Item.2160p</title>
            <guid>item-backlog</guid>
            <enclosure
              url="https://tracker.example.org/dl/backlog.torrent"
              length="1024000000"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Debian.13.ISO.2160p</title>
            <guid>item-debian-13</guid>
            <enclosure
              url="https://tracker.example.org/dl/debian13.torrent?passkey=secretabc"
              length="2048000000"
              type="application/x-bittorrent" />
          </item>
          <item>
            <title>Ubuntu.Magnet.2160p</title>
            <guid>item-ubuntu-magnet</guid>
            <magnetURI>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</magnetURI>
          </item>
        </channel>
      </rss>
      """

    let rssXMLBaseline = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>PT Feed</title>
          <item>
            <title>Backlog.Item.2160p</title>
            <guid>item-backlog</guid>
            <enclosure
              url="https://tracker.example.org/dl/backlog.torrent"
              length="1024000000"
              type="application/x-bittorrent" />
          </item>
        </channel>
      </rss>
      """

    let rssTransport = MockRSSHTTPTransport { request in
      let fallbackURL = URL(fileURLWithPath: "/")
      let url = request.url ?? fallbackURL
      if url.path.contains("rss.php") {
        let xml = modeBox.includeSecondBatch ? rssXMLBatch2 : rssXMLBaseline
        return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
      }
      if modeBox.returnHTMLForTorrent {
        return (Data("<html>Cloudflare Login</html>".utf8), Self.makeHTTPResponse(url: url))
      }
      return (torrentBytes, Self.makeHTTPResponse(url: url))
    }

    let rpcTransport = MockRSSRPCTransport { request in
      let fallbackURL = URL(fileURLWithPath: "/")
      let url = request.url ?? fallbackURL
      let body =
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        ?? [:]
      let method = body["method"] as? String ?? ""
      switch method {
      case "session-get":
        return (Self.makeSessionJSON(ptSafe: modeBox.ptSafe), Self.makeHTTPResponse(url: url))
      case "session-set":
        if !modeBox.ptSafe {
          return (Data(#"{"result":"permission denied"}"#.utf8), Self.makeHTTPResponse(url: url))
        }
        return (Data(#"{"result":"success"}"#.utf8), Self.makeHTTPResponse(url: url))
      case "torrent-add":
        let addPayload =
          #"{"result":"success","arguments":{"torrent-added":"#
          + #"{"id":77,"name":"Debian.13.ISO","hashString":"abc"}}}"#
        return (
          Data(addPayload.utf8),
          Self.makeHTTPResponse(url: url)
        )
      default:
        return (
          Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8),
          Self.makeHTTPResponse(url: url)
        )
      }
    }

    let notifier = MockRSSNotificationDeliverer()
    let rssCreds = InMemoryCredentialStore()
    let appState = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: notifier,
      rssCredentialStore: rssCreds,
      rssHTTPTransport: rssTransport
    )
    appState.notificationSettings = NotificationSettings(isEnabled: true, notifyOnRSSAutoAdd: true)
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    #expect(appState.connectionState.isConnected)

    let feed = RSSFeed(
      name: "Tracker RSS",
      redactedURLPreview: "https://tracker.example.org/rss.php?passkey=***",
      rules: [
        RSSFilterRule(
          name: "4K Releases",
          includePattern: "2160p",
          downloadDir: "/Volumes/PT/4K",
          labels: ["rss", "4k"],
          addPaused: false
        )
      ]
    )
    #expect(
      appState.saveRSSFeed(feed, rawURL: "https://tracker.example.org/rss.php?passkey=secretabc"))

    // 0. Fetch & Preview followed by first poll still baselines without auto-adding backlog
    let previewItems = await appState.testFetchRSSFeed(id: feed.id)
    #expect(previewItems.count == 1)
    #expect(appState.rssFeeds[0].lastFetchedAt != nil)
    #expect(!appState.rssFeeds[0].hasCompletedInitialBaseline)

    let baselineResult = await appState.pollRSSFeed(id: feed.id)
    #expect(baselineResult?.fetchedCount == 1)
    #expect(baselineResult?.addedCount == 0)
    #expect(appState.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(appState.rssFeeds[0].seenItemKeys.count == 1)

    // 1. HTML response fails cleanly without marking seen
    modeBox.includeSecondBatch = true
    modeBox.returnHTMLForTorrent = true
    let htmlResult = await appState.pollRSSFeed(id: feed.id)
    #expect(htmlResult?.failedCount == 1)
    #expect(htmlResult?.addedCount == 1)
    #expect(appState.rssFeeds[0].seenItemKeys.count == 2)

    // 2. PT Safe Mode fail-closed blocks unpaused add when daemon is unsafe
    modeBox.returnHTMLForTorrent = false
    modeBox.ptSafe = false
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let blockedResult = await appState.pollRSSFeed(id: feed.id)
    #expect(blockedResult?.blockedCount == 1)
    #expect(blockedResult?.addedCount == 0)
    #expect(appState.rssFeeds[0].seenItemKeys.count == 2)

    // 3. Once daemon is PT-safe, unseen .torrent item is auto-added and notified
    modeBox.ptSafe = true
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let okResult = await appState.pollRSSFeed(id: feed.id)
    #expect(okResult?.addedCount == 1)
    #expect(appState.rssFeeds[0].seenItemKeys.count == 3)
    #expect(notifier.payloads.count == 2)
    #expect(notifier.payloads.allSatisfy { !$0.body.contains("secretabc") })

    // 4. Second poll skips already-seen items (zero new torrent-add calls)
    let addCallsBefore = rpcTransport.methods.filter { $0 == "torrent-add" }.count
    let repeatResult = await appState.pollRSSFeed(id: feed.id)
    let addCallsAfter = rpcTransport.methods.filter { $0 == "torrent-add" }.count
    #expect(repeatResult?.addedCount == 0)
    #expect(addCallsBefore == addCallsAfter)

    // 5. Backward-compatible NotificationSettings decoding
    let legacyJSON = Data(#"{"isEnabled":true,"notifyOnDownloadCompleted":true}"#.utf8)
    let decodedLegacy = try JSONDecoder().decode(NotificationSettings.self, from: legacyJSON)
    #expect(decodedLegacy.notifyOnRSSAutoAdd == true)

    // 6. Localization check across all 3 locales
    for mode in [AppLanguageMode.english, .spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        #expect(!L10n.string("RSS Watcher").isEmpty)
        #expect(!L10n.string("RSS Rule Auto-Added Torrent").isEmpty)
      }
    }
  }

  @Test(
    "RSS distinguishes disconnection from rule revocation during qBittorrent version discovery",
    arguments: [false, true], [false, true])
  @MainActor
  func interruptedVersionLookup(useMagnet: Bool, disconnect: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-qbit")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = ServerProfile(name: "qB", rpcPath: "/api/v2", engine: .qbittorrent)
    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux", addPaused: true)
    let feed = RSSFeed(
      name: "Feed", redactedURLPreview: "", rules: [rule], hasCompletedInitialBaseline: true
    )
    let enclosure =
      useMagnet
      ? "<magnetURI>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</magnetURI>"
      : #"<enclosure url="https://example.org/linux.torrent" type="application/x-bittorrent" />"#
    let xml = """
      <rss version="2.0"><channel><item><title>Linux</title>
      \(enclosure)
      </item></channel></rss>
      """
    let http = MockRSSHTTPTransport { request in
      let url = try #require(request.url)
      let data = url.path == "/feed" ? Data(xml.utf8) : Self.makeMinimalTorrentData()
      return (data, Self.makeHTTPResponse(url: url))
    }
    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let rpc = MockRSSRPCTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/app/version") {
        arrival.continuation.yield()
        for await _ in release.stream {}
      }
      #expect(!url.path.hasSuffix("/torrents/add"))
      let body = url.path.hasSuffix("/webapiVersion") ? "2.11.0" : "v5.0.0"
      return (Data(body.utf8), Self.makeHTTPResponse(url: url))
    }
    let state = AppState(
      profiles: [profile], selectedProfileID: profile.id, transport: rpc,
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(), rssHTTPTransport: http
    )
    state.connectionState = .connected
    try #require(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))
    let poll = Task {
      defer { arrival.continuation.finish() }
      return await state.pollRSSFeed(id: feed.id)
    }
    var events = arrival.stream.makeAsyncIterator()
    let reachedProbe: Void? = await events.next()
    #expect(reachedProbe != nil)
    if disconnect {
      state.connectionState = .disconnected("Connection lost")
    } else {
      state.rssFeeds[0].rules[0].isEnabled = false
    }
    release.continuation.finish()
    let result = await poll.value
    if disconnect {
      #expect(result?.addedCount == 0)
      #expect(
        state.rssFeeds[0].lastErrorMessage
          == L10n.format("RSS skipped %@ because daemon is disconnected.", "Linux"))
    } else {
      #expect(result == nil)
      #expect(state.rssFeeds[0].lastErrorMessage == nil)
    }
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  enum PollChange: CaseIterable {
    case unsafeRetry, pausedRetry, unsafeAfterSubmission, disconnectBeforeRetry
    case renameDisabledRule, higherPriorityRule, markPreviewSeen
    case renameWinningRule, markSeenDuringAdd, markSeenBeforeRetry
    case enablePollingDuringOneOffAdd
  }

  @Test(
    "RSS polls honor changes during fetch, submission and retry", arguments: PollChange.allCases)
  @MainActor
  func pollStateChanges(_ change: PollChange) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-poll-changes")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let retry =
      change == .unsafeRetry || change == .pausedRetry || change == .markSeenBeforeRetry
      || change == .disconnectBeforeRetry
    let oneOff = change == .enablePollingDuringOneOffAdd
    let followUpLabels = change == .markSeenDuringAdd || oneOff
    let baseline = change == .markPreviewSeen
    let feed = RSSFeed(
      name: "Feed", redactedURLPreview: "", isEnabled: !oneOff,
      rules: [
        RSSFilterRule(name: "Other", isEnabled: false, includePattern: "Linux"),
        RSSFilterRule(
          name: "Linux", includePattern: "Linux", labels: followUpLabels ? ["rss"] : [],
          addPaused: change == .pausedRetry || followUpLabels
        ),
      ],
      hasCompletedInitialBaseline: !baseline
    )
    let old = RSSFeedItem(title: "Linux old", guid: "old")
    let new = RSSFeedItem(title: "Linux new", guid: "new")
    let previous = baseline ? "<item><title>Linux old</title><guid>old</guid></item>" : ""
    let xml = """
      <rss version="2.0"><channel>\(previous)<item><title>Linux new</title><guid>new</guid>
      <magnetURI>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</magnetURI>
      </item></channel></rss>
      """
    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let wait: @Sendable () async -> Void = {
      arrival.continuation.yield()
      for await _ in release.stream {}
    }
    let http = MockRSSHTTPTransport { request in
      if baseline { await wait() }
      return (Data(xml.utf8), Self.makeHTTPResponse(url: try #require(request.url)))
    }
    let rpc = MockRSSRPCTransport { request in
      let url = try #require(request.url)
      let response = Self.makeHTTPResponse(url: url)
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      switch body?["method"] as? String {
      case "session-get":
        return (Self.makeSessionJSON(ptSafe: true), response)
      case "torrent-add":
        let arguments = try #require(body?["arguments"] as? [String: Any])
        #expect(arguments["paused"] as? Bool == (change == .pausedRetry || followUpLabels))
        if followUpLabels { #expect(arguments["labels"] == nil) }
        if !baseline { await wait() }
        if retry && request.value(forHTTPHeaderField: "X-Transmission-Session-Id") == nil {
          let challenge = try #require(
            HTTPURLResponse(
              url: url, statusCode: 409, httpVersion: nil,
              headerFields: ["X-Transmission-Session-Id": "rotated"]
            ))
          return (Data(), challenge)
        }
        let json =
          #"{"result":"success","arguments":{"torrent-added":"#
          + #"{"id":77,"name":"Linux","hashString":"abc"}}}"#
        return (Data(json.utf8), response)
      default:
        return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), response)
      }
    }
    let state = AppState(
      transport: rpc, userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(), rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = followUpLabels ? SessionConfig(rpcVersion: 16) : SessionConfig()
    state.isRSSManagerPresented = true
    try #require(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))
    if baseline { state.rssPreviewItemsByFeedID[feed.id] = [old] }
    let poll = Task {
      defer { arrival.continuation.finish() }
      return await state.pollRSSFeed(id: feed.id)
    }
    var events = arrival.stream.makeAsyncIterator()
    let reachedGate: Void? = await events.next()
    #expect(reachedGate != nil)
    switch change {
    case .unsafeRetry, .pausedRetry, .unsafeAfterSubmission:
      state.sessionConfig = SessionConfig(dhtEnabled: true)
    case .disconnectBeforeRetry:
      state.connectionState = .disconnected("Connection lost")
      state.sessionConfig = nil
    case .renameDisabledRule:
      state.rssFeeds[0].rules[0].name = "Renamed"
    case .renameWinningRule:
      var renamed = feed.rules[1]
      renamed.name = "Renamed"
      #expect(state.saveRSSRule(renamed, forFeedID: feed.id))
    case .higherPriorityRule:
      state.rssFeeds[0].rules[0].isEnabled = true
    case .enablePollingDuringOneOffAdd:
      var updated = state.rssFeeds[0]
      updated.isEnabled = true
      #expect(state.saveRSSFeed(updated, rawURL: nil))
    case .markPreviewSeen, .markSeenDuringAdd, .markSeenBeforeRetry:
      state.markAllRSSItemsSeen(forFeedID: feed.id)
      #expect(state.rssFeeds[0].seenItemKeys == [baseline ? old.id : new.id])
    }
    release.continuation.finish()
    let result = await poll.value
    switch change {
    case .unsafeRetry:
      #expect(result?.blockedCount == 1)
      #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    case .higherPriorityRule:
      #expect(result == nil)
      #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    case .markSeenBeforeRetry:
      #expect(result?.addedCount == 0)
    case .disconnectBeforeRetry:
      #expect(result?.addedCount == 0)
      #expect(result?.blockedCount == 0)
      #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
      #expect(
        state.rssFeeds[0].lastErrorMessage
          == L10n.format("RSS skipped %@ because daemon is disconnected.", new.title))
    case .pausedRetry, .unsafeAfterSubmission, .renameDisabledRule, .markPreviewSeen,
      .renameWinningRule, .markSeenDuringAdd, .enablePollingDuringOneOffAdd:
      #expect(result?.matchedCount == 1)
      #expect(result?.addedCount == 1)
      #expect(state.rssFeeds[0].seenItemKeys.contains(new.id))
      if followUpLabels {
        let sets = rpc.payloads.filter { $0["method"] as? String == "torrent-set" }
        #expect(sets.count == 1)
        let args = try #require(sets.first?["arguments"] as? [String: Any])
        #expect(args["ids"] as? [Int] == [77])
        #expect(args["labels"] as? [String] == ["rss"])
      }
      if baseline { #expect(state.rssFeeds[0].seenItemKeys.contains(old.id)) }
      let next = await state.pollRSSFeed(id: feed.id, enabledOnly: oneOff)
      #expect(next?.addedCount == 0)
    }
    let attempts = rpc.methods.filter { $0 == "torrent-add" }.count
    #expect(attempts == (change == .pausedRetry ? 2 : 1))
    if change == .disconnectBeforeRetry {
      state.connectionState = .connected
      state.sessionConfig = SessionConfig()
      let recovered = await state.pollRSSFeed(id: feed.id)
      #expect(recovered?.addedCount == 1)
      #expect(state.rssFeeds[0].seenItemKeys == [new.id])
      #expect(state.rssFeeds[0].lastErrorMessage == nil)
      #expect(rpc.methods.filter { $0 == "torrent-add" }.count == 2)
    }
  }

  @Test("Revoking a rule mid-download preserves earlier and later imports in the same poll")
  @MainActor
  func revokeMiddleRule() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-revoke-middle")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let titles = ["First", "Middle", "Last"]
    let feed = RSSFeed(
      name: "Feed", redactedURLPreview: "",
      rules: titles.map {
        RSSFilterRule(name: $0, includePattern: $0, downloadDir: "/\($0)", addPaused: true)
      },
      hasCompletedInitialBaseline: true
    )
    let items = titles.map { title in
      """
      <item><title>\(title)</title><guid>\(title)</guid>
      <link>https://example.org/\(title).torrent</link></item>
      """
    }.joined()
    let xml = #"<rss version="2.0"><channel>\#(items)</channel></rss>"#
    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let http = MockRSSHTTPTransport { request in
      let url = try #require(request.url)
      if url.path == "/feed" { return (Data(xml.utf8), Self.makeHTTPResponse(url: url)) }
      if url.path == "/Middle.torrent" {
        arrival.continuation.yield()
        for await _ in release.stream {}
      }
      let name = url.deletingPathExtension().lastPathComponent
      return (Self.makeMinimalTorrentData(name: name), Self.makeHTTPResponse(url: url))
    }
    let rpc = MockRSSRPCTransport { request in
      let response = Self.makeHTTPResponse(url: try #require(request.url))
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      switch body?["method"] as? String {
      case "torrent-add":
        let args = try #require(body?["arguments"] as? [String: Any])
        let dir = try #require(args["download-dir"] as? String)
        let name = String(dir.dropFirst())
        let id = name == "First" ? 1 : 2
        let json =
          #"{"result":"success","arguments":{"torrent-added":"#
          + #"{"id":\#(id),"name":"\#(name)","hashString":"abc\#(id)"}}}"#
        return (Data(json.utf8), response)
      case "session-get":
        return (Self.makeSessionJSON(ptSafe: true), response)
      default:
        return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), response)
      }
    }
    let notifier = MockRSSNotificationDeliverer()
    let state = AppState(
      transport: rpc, userDefaults: defaults, autoStartPolling: false,
      notificationDeliverer: notifier, rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.notificationSettings = NotificationSettings(isEnabled: true, notifyOnRSSAutoAdd: true)
    state.connectionState = .connected
    try #require(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))
    let poll = Task {
      defer { arrival.continuation.finish() }
      return await state.pollRSSFeed(id: feed.id)
    }
    var events = arrival.stream.makeAsyncIterator()
    let reachedMiddle: Void? = await events.next()
    #expect(reachedMiddle != nil)
    state.deleteRSSRule(id: feed.rules[1].id, fromFeedID: feed.id)
    release.continuation.finish()
    let result = await poll.value
    #expect(result?.matchedCount == 2)
    #expect(result?.addedCount == 2)
    #expect(rpc.methods.filter { $0 == "torrent-add" }.count == 2)
    #expect(rpc.methods.filter { $0 == "torrent-get" }.count == 1)
    let expected = ["First", "Last"]
    let notifications = notifier.payloads.filter { $0.category == .rssAutoAdded }
    #expect(notifications.map(\.body) == expected)
    #expect(state.rssFeeds[0].seenItemKeys == expected.map { RSSFeedItem(title: $0, guid: $0).id })
  }

  enum SafetyCheckStage: CaseIterable {
    case initial, metainfo, magnet
  }

  enum SafetyCheckChange: CaseIterable {
    case removeRule, disconnect, unchanged
  }

  @Test(
    "RSS classifies a failed PT safety check before displaying a warning",
    arguments: SafetyCheckStage.allCases, SafetyCheckChange.allCases)
  @MainActor
  func failedSafetyCheck(stage: SafetyCheckStage, change: SafetyCheckChange) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-failed-safety")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux")
    let feed = RSSFeed(
      name: "Feed", redactedURLPreview: "", rules: [rule], hasCompletedInitialBaseline: true
    )
    let link =
      stage == .magnet
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      : "https://example.org/file.torrent"
    let xml = """
      <rss version="2.0"><channel><item><title>Linux</title><link>\(link)</link>
      </item></channel></rss>
      """
    let http = MockRSSHTTPTransport { request in
      let url = try #require(request.url)
      let data = url.path == "/feed" ? Data(xml.utf8) : Self.makeMinimalTorrentData()
      return (data, Self.makeHTTPResponse(url: url))
    }
    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let rpc = MockRSSRPCTransport { request in
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      #expect(body?["method"] as? String == "session-get")
      arrival.continuation.yield()
      for await _ in release.stream {}
      throw URLError(.networkConnectionLost)
    }
    let state = AppState(
      transport: rpc, userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(), rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = stage == .initial ? nil : SessionConfig()
    try #require(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))
    let poll = Task {
      defer { arrival.continuation.finish() }
      return await state.pollRSSFeed(id: feed.id)
    }
    var events = arrival.stream.makeAsyncIterator()
    let reachedCheck: Void? = await events.next()
    #expect(reachedCheck != nil)
    switch change {
    case .disconnect:
      state.connectionState = .disconnected("Connection lost")
      state.sessionConfig = nil
    case .removeRule:
      state.deleteRSSRule(id: rule.id, fromFeedID: feed.id)
    case .unchanged:
      break
    }
    release.continuation.finish()
    let result = await poll.value
    #expect(rpc.methods == ["session-get"])
    #expect(http.requestedURLs.count == (stage == .metainfo ? 2 : 1))
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    switch change {
    case .disconnect:
      #expect(state.actionNotice == nil)
      #expect(result?.addedCount == 0)
      #expect(result?.blockedCount == 0)
      #expect(
        state.rssFeeds[0].lastErrorMessage
          == L10n.format("RSS skipped %@ because daemon is disconnected.", "Linux"))
    case .removeRule:
      #expect(state.actionNotice == nil)
      #expect(result == nil)
      #expect(state.rssFeeds[0].lastErrorMessage == nil)
    case .unchanged:
      #expect(result?.blockedCount == 1)
      #expect(state.actionNotice?.style == .warning)
      #expect(
        state.actionNotice?.message
          == L10n.format("RSS held %lld item(s) until PT Safe Mode is verified.", Int64(1)))
    }
  }

  enum ImportChange: CaseIterable {
    case switchServer, editEndpoint, deleteFeed, disableFeed, disableRule
    case changeRuleDirectory, changeRuleLabels, changeRulePaused
    case oneOffPoll, disableRuleDuringOneOffPoll
    case pauseAndSwitch, manualSwitch, removeRuleDuringSafetyCheck, unchanged
    case rotateDuringPreview, rotateDuringFetch, rotateDuringDownload, manualRotate, sameURL
    case removeRuleDuringLabels, disableRuleDuringFailedLabels, unchangedWithLabels
    case refreshFailureDuringAdd, refreshFailureDuringMagnetAdd
    case disconnectDuringDownload, manualDisconnectDuringDownload

    enum Stage { case feed, metadata, safety, add, labels }

    var stage: Stage {
      switch self {
      case .rotateDuringPreview, .rotateDuringFetch: .feed
      case .removeRuleDuringSafetyCheck: .safety
      case .refreshFailureDuringAdd, .refreshFailureDuringMagnetAdd: .add
      case .removeRuleDuringLabels, .disableRuleDuringFailedLabels, .unchangedWithLabels: .labels
      default: .metadata
      }
    }
  }

  @Test(
    "RSS validates the original destination, feed URL and rule through finalization",
    arguments: ImportChange.allCases)
  @MainActor
  func guardedImport(_ change: ImportChange) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-import")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let a = ServerProfile(name: "A", host: "a.example.org", port: 9091)
    let b = ServerProfile(name: "B", host: "b.example.org", port: 9091)
    let rule = RSSFilterRule(
      name: "Linux", includePattern: "Linux", downloadDir: "/A",
      labels: change.stage == .labels ? ["rss"] : [],
      addPaused: change == .pauseAndSwitch || change.stage == .labels
    )
    let oneOff = change == .oneOffPoll || change == .disableRuleDuringOneOffPoll
    let feed = RSSFeed(
      name: "Feed", redactedURLPreview: "", isEnabled: !oneOff,
      rules: [rule], hasCompletedInitialBaseline: true
    )
    let link = "https://example.org/file.torrent"
    let enclosure =
      change == .disableRuleDuringFailedLabels || change == .refreshFailureDuringMagnetAdd
      ? "<magnetURI>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</magnetURI>"
      : #"<enclosure url="\#(link)" type="application/x-bittorrent" />"#
    let xml = """
      <rss version="2.0"><channel><item><title>Linux</title>
      \(enclosure)
      </item></channel></rss>
      """
    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let wait: @Sendable (ImportChange.Stage) async -> Void = { stage in
      guard change.stage == stage else { return }
      arrival.continuation.finish()
      for await _ in release.stream {}
    }
    let http = MockRSSHTTPTransport { request in
      let url = try #require(request.url)
      if url.absoluteString == link {
        await wait(.metadata)
        return (Self.makeMinimalTorrentData(), Self.makeHTTPResponse(url: url))
      }
      await wait(.feed)
      return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
    }
    let rpc = MockRSSRPCTransport { request in
      let response = Self.makeHTTPResponse(url: try #require(request.url))
      let body =
        try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      switch body?["method"] as? String {
      case "session-get":
        await wait(.safety)
        return (Self.makeSessionJSON(ptSafe: true), response)
      case "torrent-set":
        await wait(.labels)
        if change == .disableRuleDuringFailedLabels {
          return (Data(#"{"result":"permission denied"}"#.utf8), response)
        }
        return (Data(#"{"result":"success"}"#.utf8), response)
      case "torrent-add":
        #expect(request.url?.host == a.host)
        await wait(.add)
        let json =
          #"{"result":"success","arguments":{"torrent-added":"#
          + #"{"id":77,"name":"Linux","hashString":"abc"}}}"#
        return (Data(json.utf8), response)
      case "torrent-get"
      where change.stage == .add || change == .disconnectDuringDownload
        || change == .manualDisconnectDuringDownload:
        throw URLError(.networkConnectionLost)
      default:
        return (Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8), response)
      }
    }
    let state = AppState(
      profiles: [a, b], selectedProfileID: a.id, transport: rpc,
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(), rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = change.stage == .labels ? SessionConfig(rpcVersion: 16) : SessionConfig()
    if change.stage == .add {
      // Complete the initial handshake so a refresh can run while torrent-add is pending.
      _ = try await state.liveRPCClientForIntents.getSession()
    }
    let originalURL = "https://example.org/feed?passkey=original"
    try #require(state.saveRSSFeed(feed, rawURL: originalURL))
    let task = Task {
      defer { arrival.continuation.finish() }
      if oneOff {
        await state.pollAllEnabledRSSFeeds(dueOnly: true)
        #expect(http.requestedURLs.isEmpty)
      }
      if change == .rotateDuringPreview {
        let items = await state.testFetchRSSFeed(id: feed.id)
        #expect(items.isEmpty)
        #expect(state.rssPreviewItemsByFeedID[feed.id] == nil)
        return false
      }
      if change == .manualSwitch || change == .manualRotate
        || change == .manualDisconnectDuringDownload
      {
        return await state.addRSSItemNow(
          feedID: feed.id, item: RSSFeedItem(title: "Linux", downloadURL: link), matchedRule: rule
        )
      }
      return await state.pollRSSFeed(id: feed.id)?.addedCount == 1
    }
    for await _ in arrival.stream {}
    switch change {
    case .switchServer, .pauseAndSwitch, .manualSwitch:
      state.selectProfile(b.id)
      state.connectionState = .connected
    case .editEndpoint:
      state.profiles[0].port += 1
    case .refreshFailureDuringAdd, .refreshFailureDuringMagnetAdd,
      .disconnectDuringDownload, .manualDisconnectDuringDownload:
      await state.refresh(forceFullSync: true)
      #expect(!state.connectionState.isConnected)
    case .deleteFeed:
      state.deleteRSSFeed(id: feed.id)
    case .disableFeed:
      state.rssFeeds[0].isEnabled = false
    case .rotateDuringPreview, .rotateDuringFetch, .rotateDuringDownload, .manualRotate, .sameURL:
      let preview = state.rssFeeds[0].redactedURLPreview
      let url = change == .sameURL ? originalURL : "https://example.org/feed?passkey=replaced"
      #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: url))
      #expect(state.rssFeeds[0].redactedURLPreview == preview)
    case .disableRule, .disableRuleDuringFailedLabels, .disableRuleDuringOneOffPoll:
      state.rssFeeds[0].rules[0].isEnabled = false
    case .changeRuleDirectory:
      state.rssFeeds[0].rules[0].downloadDir = "/B"
    case .changeRuleLabels:
      state.rssFeeds[0].rules[0].labels = ["changed"]
    case .changeRulePaused:
      state.rssFeeds[0].rules[0].addPaused = true
    case .removeRuleDuringSafetyCheck, .removeRuleDuringLabels:
      state.deleteRSSRule(id: rule.id, fromFeedID: feed.id)
    case .unchanged, .unchangedWithLabels, .oneOffPoll:
      break
    }
    release.continuation.finish()
    let added = await task.value
    if change == .disconnectDuringDownload || change == .manualDisconnectDuringDownload {
      #expect(http.requestedURLs.contains { $0.absoluteString == link })
      let message = L10n.format("RSS skipped %@ because daemon is disconnected.", "Linux")
      if change == .manualDisconnectDuringDownload {
        #expect(state.actionNotice?.style == .warning)
        #expect(state.actionNotice?.message == message)
      } else {
        #expect(state.rssFeeds[0].lastErrorMessage == message)
      }
    }
    if oneOff {
      #expect(http.requestedURLs.contains { $0.absoluteString == link })
      #expect(!state.rssFeeds[0].isEnabled)
    }
    let expected =
      change == .unchanged || change == .unchangedWithLabels || change == .sameURL
      || change == .oneOffPoll || change.stage == .add
    let submitted = expected || change.stage == .labels
    #expect(added == expected)
    if change.stage == .add {
      state.connectionState = .connected
      state.sessionConfig = SessionConfig()
      let nextPoll = await state.pollRSSFeed(id: feed.id)
      #expect(nextPoll?.addedCount == 0)
    }
    #expect(rpc.methods.filter { $0 == "torrent-add" }.count == (submitted ? 1 : 0))
    #expect((state.rssFeeds.first?.seenItemKeys.count ?? 0) == (expected ? 1 : 0))
    if change.stage == .labels {
      #expect(rpc.methods.contains("torrent-set"))
      #expect(state.actionNotice?.style == (expected ? .success : nil))
    }
  }

  @Test("RSS background scheduler stays active across server profile switches")
  @MainActor
  func testSchedulerSurvivesProfileSwitch() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-scheduler")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = ServerProfile(name: "Server A", host: "127.0.0.1", port: 9091)
    let profileB = ServerProfile(name: "Server B", host: "127.0.0.1", port: 9092)
    let localhostURL = try #require(URL(string: "http://localhost"))
    let appState = AppState(
      profiles: [profileA, profileB],
      selectedProfileID: profileA.id,
      transport: MockRSSRPCTransport { _ in
        (Self.makeSessionJSON(ptSafe: true), Self.makeHTTPResponse(url: localhostURL))
      },
      userDefaults: defaults,
      autoStartPolling: true,
      deferInteractiveStartup: false,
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
    defer { appState.stopPolling() }

    #expect(appState.isRSSSchedulerRunning)
    appState.selectProfile(profileB.id)
    #expect(appState.isRSSSchedulerRunning)
  }

  @Test("RSSFeedStore file-backed write failure propagates off main thread and recovers")
  func testRSSFeedStoreFileBackedFailureAndRecovery() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-file-failure")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-rss-issue211-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let parentPath = tempDir.appendingPathComponent("parent", isDirectory: false)
    let fileURL = parentPath.appendingPathComponent("feeds.json", isDirectory: false)
    // Make parent a regular file so directory creation / atomic write fails.
    try Data("blocker".utf8).write(to: parentPath)

    let store = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: InMemoryCredentialStore(),
      fileURL: fileURL
    )
    let feed = RSSFeed(
      name: "Blocked Feed",
      redactedURLPreview: "https://tracker.example.org/rss.xml"
    )

    final class CallbackBox: @unchecked Sendable {
      let lock = NSLock()
      var wasMainThread: Bool?
      var succeeded: Bool?
    }
    let failureBox = CallbackBox()
    let failureDone = DispatchSemaphore(value: 0)
    try store.saveFeeds([feed]) { result in
      failureBox.lock.lock()
      failureBox.wasMainThread = Thread.isMainThread
      if case .success = result {
        failureBox.succeeded = true
      } else {
        failureBox.succeeded = false
      }
      failureBox.lock.unlock()
      failureDone.signal()
    }
    #expect(failureDone.wait(timeout: .now() + 5) == .success)
    failureBox.lock.lock()
    #expect(failureBox.wasMainThread == false)
    #expect(failureBox.succeeded == false)
    failureBox.lock.unlock()

    var flushError: (any Error)?
    do {
      try store.flush()
    } catch {
      flushError = error
    }
    #expect(flushError != nil)
    #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    #expect(store.loadFeeds().isEmpty)

    // Remove the blocking regular file and retry the save.
    try FileManager.default.removeItem(at: parentPath)
    let recoveryBox = CallbackBox()
    let recoveryDone = DispatchSemaphore(value: 0)
    try store.saveFeeds([feed]) { result in
      recoveryBox.lock.lock()
      recoveryBox.wasMainThread = Thread.isMainThread
      if case .success = result {
        recoveryBox.succeeded = true
      } else {
        recoveryBox.succeeded = false
      }
      recoveryBox.lock.unlock()
      recoveryDone.signal()
    }
    #expect(recoveryDone.wait(timeout: .now() + 5) == .success)
    recoveryBox.lock.lock()
    #expect(recoveryBox.wasMainThread == false)
    #expect(recoveryBox.succeeded == true)
    recoveryBox.lock.unlock()

    try store.flush()
    let reloaded = store.loadFeeds()
    #expect(reloaded.count == 1)
    #expect(reloaded.first?.name == "Blocked Feed")
  }

  @Test("AppState retains recoverable RSS edits and protects URLs on failed delete until retry")
  @MainActor
  func testAppStateRSSFileFailureRecoveryAndDeleteSafety() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-appstate-recovery")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-rss-appstate-\(UUID().uuidString)", isDirectory: true)
    let feedsDir = tempDir.appendingPathComponent("feeds", isDirectory: true)
    try FileManager.default.createDirectory(at: feedsDir, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: feedsDir.path)
      try? FileManager.default.removeItem(at: tempDir)
    }

    let fileURL = feedsDir.appendingPathComponent("rss-feeds-v1.json", isDirectory: false)
    let credStore = InMemoryCredentialStore()
    let localhostURL = try #require(URL(string: "http://localhost"))
    let feedAID = UUID()
    let feedBID = UUID()
    let secretA = "https://tracker.example.org/rss.php?passkey=secretalpha111"
    let secretAUpdated = "https://tracker.example.org/rss.php?passkey=secretalpha222"
    let secretB = "https://tracker.example.org/other.php?passkey=secretbeta333"

    let makeState: () -> AppState = {
      AppState(
        transport: MockRSSRPCTransport { _ in
          (Self.makeSessionJSON(ptSafe: true), Self.makeHTTPResponse(url: localhostURL))
        },
        userDefaults: defaults,
        autoStartPolling: false,
        credentialStore: InMemoryCredentialStore(),
        rssCredentialStore: credStore,
        rssFileURL: fileURL,
        pushSecretStore: InMemoryCredentialStore(),
        transferHistoryStore: InMemoryTransferHistoryStore()
      )
    }

    let initialState = makeState()
    let initialRule = RSSFilterRule(
      name: "Initial",
      matchMode: .keywords,
      includePattern: "1080p"
    )
    let feedA = RSSFeed(
      id: feedAID,
      name: "Feed A",
      redactedURLPreview: "",
      rules: [initialRule],
      seenItemKeys: [],
      hasCompletedInitialBaseline: false
    )
    let feedB = RSSFeed(
      id: feedBID,
      name: "Feed B",
      redactedURLPreview: "",
      hasCompletedInitialBaseline: false
    )
    #expect(initialState.saveRSSFeed(feedA, rawURL: secretA))
    #expect(initialState.saveRSSFeed(feedB, rawURL: secretB))
    try initialState.flushRSSFeeds()
    await Self.waitUntil {
      !initialState.hasPendingRSSSave
    }

    let initialDiskJSON = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(!initialDiskJSON.contains("secretalpha111"))
    #expect(!initialDiskJSON.contains("secretbeta333"))
    #expect(try credStore.loadPassword(for: feedAID) == secretA)
    #expect(try credStore.loadPassword(for: feedBID) == secretB)

    // Make the parent directory read-only so subsequent atomic writes fail.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: feedsDir.path)

    // Update feed A name, URL, rules, baseline, and seen keys.
    var editedA = try #require(initialState.rssFeeds.first(where: { $0.id == feedAID }))
    editedA.name = "Feed A Edited"
    editedA.hasCompletedInitialBaseline = true
    editedA.markSeenKeys(["item-1", "item-2"])
    #expect(initialState.saveRSSFeed(editedA, rawURL: secretAUpdated))

    let addedRule = RSSFilterRule(
      name: "UHD",
      matchMode: .keywords,
      includePattern: "2160p"
    )
    #expect(initialState.saveRSSRule(addedRule, forFeedID: feedAID))

    // Add feed C while persistence is failing; URL must stay staged in memory only.
    let feedCID = UUID()
    let secretC = "https://tracker.example.org/new.php?passkey=secretgamma444"
    let feedC = RSSFeed(
      id: feedCID,
      name: "Feed C",
      redactedURLPreview: "",
      hasCompletedInitialBaseline: false
    )
    #expect(initialState.saveRSSFeed(feedC, rawURL: secretC))
    #expect(initialState.loadRSSFeedURL(for: feedCID) == secretC)

    // Delete feed B while persistence is failing; URL must remain in credential storage.
    initialState.deleteRSSFeed(id: feedBID)

    #expect(throws: (any Error).self) {
      try initialState.flushRSSFeeds()
    }
    await Self.waitUntil {
      initialState.lastRSSPersistErrorMessage != nil
    }

    #expect(initialState.hasPendingRSSSave)
    let errorMessage = try #require(initialState.lastRSSPersistErrorMessage)
    #expect(!errorMessage.contains("secretalpha222"))
    #expect(!errorMessage.contains("secretbeta333"))
    #expect(!errorMessage.contains("secretgamma444"))
    #expect(initialState.actionNotice?.style == .error)
    // Failed edit/add/delete must not split-brain or orphan URLs in Keychain.
    #expect(try credStore.loadPassword(for: feedAID) == secretA)
    #expect(try credStore.loadPassword(for: feedBID) == secretB)
    #expect(try credStore.loadPassword(for: feedCID) == nil)

    // Reopening before recovery still sees the previous persisted state with intact URLs.
    let beforeRecovery = makeState()
    #expect(beforeRecovery.rssFeeds.count == 2)
    let diskFeedA = try #require(beforeRecovery.rssFeeds.first(where: { $0.id == feedAID }))
    #expect(diskFeedA.name == "Feed A")
    #expect(diskFeedA.rules.count == 1)
    #expect(!diskFeedA.hasCompletedInitialBaseline)
    #expect(diskFeedA.seenItemKeys.isEmpty)
    #expect(beforeRecovery.rssFeeds.contains(where: { $0.id == feedBID }))
    #expect(!beforeRecovery.rssFeeds.contains(where: { $0.id == feedCID }))

    // Restore directory write permission and retry the pending save.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: feedsDir.path)
    #expect(initialState.retryRSSFeedSave())
    try initialState.flushRSSFeeds()
    await Self.waitUntil {
      !initialState.hasPendingRSSSave
    }

    #expect(!initialState.hasPendingRSSSave)
    #expect(initialState.lastRSSPersistErrorMessage == nil)
    // Now that disk state is updated, Keychain matches metadata for all three feeds.
    #expect(try credStore.loadPassword(for: feedBID) == nil)
    #expect(try credStore.loadPassword(for: feedAID) == secretAUpdated)
    #expect(try credStore.loadPassword(for: feedCID) == secretC)

    // Reopen and verify the newest successful state persisted cleanly without raw URLs.
    let afterRecovery = makeState()
    #expect(afterRecovery.rssFeeds.count == 2)
    let recoveredA = try #require(afterRecovery.rssFeeds.first(where: { $0.id == feedAID }))
    #expect(recoveredA.name == "Feed A Edited")
    #expect(recoveredA.rules.count == 2)
    #expect(recoveredA.rules.contains(where: { $0.id == addedRule.id }))
    #expect(recoveredA.hasCompletedInitialBaseline)
    #expect(recoveredA.seenItemKeys == ["item-1", "item-2"])
    #expect(afterRecovery.rssFeeds.contains(where: { $0.id == feedCID }))

    let recoveredJSON = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(!recoveredJSON.contains("secretalpha222"))
    #expect(!recoveredJSON.contains("secretalpha111"))
    #expect(!recoveredJSON.contains("secretbeta333"))
    #expect(!recoveredJSON.contains("secretgamma444"))
  }

  @Test("RSS shutdown flush commits credentials before a later failed edit or deletion")
  @MainActor
  func testRSSShutdownFlushAndOverlappingChanges() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-shutdown")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = directory.appendingPathComponent("feeds.json")
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: directory.path)
      try? FileManager.default.removeItem(at: directory)
    }
    let credentials = InMemoryCredentialStore()
    func openState() -> AppState {
      AppState(
        userDefaults: defaults, autoStartPolling: false,
        rssCredentialStore: credentials, rssFileURL: file)
    }
    let state = openState()
    let first = RSSFeed(name: "First", redactedURLPreview: "")
    let second = RSSFeed(name: "Second", redactedURLPreview: "")
    let firstURL = "https://example.org/first?passkey=one"
    let secondURL = "https://example.org/second?passkey=two"
    #expect(state.saveRSSFeed(first, rawURL: firstURL))
    #expect(state.saveRSSFeed(second, rawURL: secondURL))
    // Termination does not yield to queued MainActor callbacks.
    state.flushTransferHistory()
    #expect(try credentials.loadPassword(for: first.id) == firstURL)
    #expect(try credentials.loadPassword(for: second.id) == secondURL)

    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
    state.deleteRSSFeed(id: first.id)
    var draft = RSSSettingsURLDraft()
    draft.text = "https://example.org/replacement"
    let acceptedReplacement = draft.save(second, in: state)
    #expect(acceptedReplacement)
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    await Self.waitUntil { state.lastRSSPersistErrorMessage != nil }
    let reopened = openState()
    #expect(reopened.rssFeeds.count == 2)
    #expect(reopened.loadRSSFeedURL(for: first.id) == firstURL)
    #expect(reopened.loadRSSFeedURL(for: second.id) == secondURL)

    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
    // Leaving the replacement blank must keep a pending URL, even after a failed write.
    #expect(state.loadRSSFeedURL(for: second.id) == "https://example.org/replacement")
    let cleanupError = KeychainCredentialStoreError.invalidData
    credentials.setForcedDeleteError(cleanupError)
    #expect(state.saveRSSFeed(second, rawURL: nil))
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    #expect(openState().loadRSSFeedURL(for: second.id) == "https://example.org/replacement")

    // The replacement was published. A cleanup retry must not replay it, even before the
    // main actor processes the completion or when the credential has since changed.
    let rotated = "https://example.org/rotated"
    try credentials.savePassword(rotated, for: second.id)
    #expect(state.loadRSSFeedURL(for: second.id) == rotated)
    #expect(state.retryRSSFeedSave())
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    #expect(try credentials.loadPassword(for: second.id) == rotated)
    await Self.waitUntil { state.lastRSSPersistErrorMessage == cleanupError.localizedDescription }
    #expect(state.lastRSSPersistErrorMessage == cleanupError.localizedDescription)
    #expect(state.hasPendingRSSSave)
    #expect(try credentials.loadPassword(for: first.id) == firstURL)
    // Saving only the name while cleanup is pending must not resubmit the old field.
    var renamed = try #require(state.rssFeeds.first { $0.id == second.id })
    renamed.name = "Renamed"
    #expect(draft.isCommitted(in: state))
    let acceptedRename = draft.save(renamed, in: state)
    #expect(acceptedRename)
    #expect(draft.text.isEmpty)
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    #expect(try credentials.loadPassword(for: second.id) == rotated)
    #expect(openState().rssFeeds.first?.name == "Renamed")
    credentials.setForcedDeleteError(nil)
    #expect(state.retryRSSFeedSave())
    try state.flushRSSFeeds()
    await Self.waitUntil { !state.hasPendingRSSSave }
    #expect(!state.hasPendingRSSSave)
    #expect(try credentials.loadPassword(for: first.id) == nil)
    #expect(openState().loadRSSFeedURL(for: second.id) == rotated)
    draft.text = "https://example.org/replacement"
    let acceptedNewEdit = draft.save(renamed, in: state)
    #expect(acceptedNewEdit)
    draft.text = "https://example.org/next-edit"
    try state.flushRSSFeeds()
    #expect(!draft.isCommitted(in: state))
    #expect(try credentials.loadPassword(for: second.id) == "https://example.org/replacement")
  }

  @Test("File-backed RSS keeps the last usable snapshot when Keychain rejects a save")
  @MainActor
  func testRSSFileCredentialFailure() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-credentials")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("feeds.json")
    let credentials = InMemoryCredentialStore()
    func openState() -> AppState {
      AppState(
        userDefaults: defaults, autoStartPolling: false,
        rssCredentialStore: credentials, rssFileURL: file)
    }
    let state = openState()
    var feed = RSSFeed(name: "Original", redactedURLPreview: "")
    let added = RSSFeed(name: "New", redactedURLPreview: "")
    let originalURL = "https://example.org/original"
    let editedURL = "https://example.org/edited"
    let addedURL = "https://example.org/new"
    #expect(state.saveRSSFeed(feed, rawURL: originalURL))
    try state.flushRSSFeeds()
    await Self.waitUntil { !state.hasPendingRSSSave }

    credentials.setForcedSaveError(KeychainCredentialStoreError.invalidData)
    feed.name = "Edited"
    #expect(state.saveRSSFeed(feed, rawURL: editedURL))
    #expect(state.saveRSSFeed(added, rawURL: addedURL))
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    await Self.waitUntil { state.lastRSSPersistErrorMessage != nil }
    #expect(state.hasPendingRSSSave)
    let reopened = openState()
    #expect(reopened.rssFeeds.map(\.name) == ["Original"])
    #expect(reopened.loadRSSFeedURL(for: feed.id) == originalURL)
    #expect(reopened.loadRSSFeedURL(for: added.id) == nil)

    credentials.setForcedSaveError(nil)
    #expect(state.retryRSSFeedSave())
    try state.flushRSSFeeds()
    await Self.waitUntil { !state.hasPendingRSSSave }
    let recovered = openState()
    #expect(recovered.rssFeeds.map(\.name) == ["Edited", "New"])
    #expect(recovered.loadRSSFeedURL(for: feed.id) == editedURL)
    #expect(recovered.loadRSSFeedURL(for: added.id) == addedURL)

    // Allow staging but force the final rename to fail after the credential update.
    let backup = directory.appendingPathComponent("backup.json")
    try FileManager.default.moveItem(at: file, to: backup)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    #expect(state.saveRSSFeed(feed, rawURL: originalURL))
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: backup, to: file)
    #expect(openState().loadRSSFeedURL(for: feed.id) == editedURL)
  }

  @Test("Deleting duplicate saved RSS rows cannot leave a feed without its shared URL")
  @MainActor
  func testRSSDuplicateDeletion() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-duplicates")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let feed = RSSFeed(name: "Duplicate", redactedURLPreview: "")
    let credentials = InMemoryCredentialStore(initialPasswords: [feed.id: "https://example.org"])
    try JSONEncoder().encode([feed, feed]).write(to: file)
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: credentials, rssFileURL: file)
    #expect(state.rssFeeds.count == 2)
    state.deleteRSSFeed(id: feed.id)
    try state.flushRSSFeeds()
    #expect(state.rssFeeds.isEmpty)
    #expect(try JSONDecoder().decode([RSSFeed].self, from: Data(contentsOf: file)).isEmpty)
    #expect(try credentials.loadPassword(for: feed.id) == nil)
  }

  @Test("Explicit URL replacement repairs undecodable RSS credentials but respects read errors")
  @MainActor
  func testRSSCredentialRepair() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-repair")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    var feed = RSSFeed(name: "Before", redactedURLPreview: "")
    try JSONEncoder().encode([feed]).write(to: file)
    feed.name = "After"
    let url = "https://example.org/replacement"
    for error in [
      KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed), .invalidData,
    ] {
      let credentials = InMemoryCredentialStore(forcedLoadError: error)
      let state = AppState(
        userDefaults: defaults, autoStartPolling: false,
        rssCredentialStore: credentials, rssFileURL: file)
      #expect(state.saveRSSFeed(feed, rawURL: url))
      if error == .invalidData {
        try state.flushRSSFeeds()
        #expect(credentials.snapshot()[feed.id] == url)
      } else {
        #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
        #expect(credentials.snapshot().isEmpty)
      }
      let saved = try JSONDecoder().decode([RSSFeed].self, from: Data(contentsOf: file))
      #expect(saved.first?.name == (error == .invalidData ? "After" : "Before"))
    }
  }

  @Test("RSS credential cleanup continues past a denied deletion", arguments: [false, true])
  func testRSSIndependentCredentialCleanup(fileBacked: Bool) throws {
    struct SelectiveStore: CredentialStoring {
      let storage: InMemoryCredentialStore
      let deniedID: UUID

      func loadPassword(for profileID: UUID) throws -> String? {
        try storage.loadPassword(for: profileID)
      }

      func savePassword(_ password: String, for profileID: UUID) throws {
        try storage.savePassword(password, for: profileID)
      }

      func deletePassword(for profileID: UUID) throws {
        if profileID == deniedID {
          throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
        }
        try storage.deletePassword(for: profileID)
      }
    }

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-cleanup")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let changes = [
      UUID(): RSSFeedStore.URLChange(replacement: nil),
      UUID(): RSSFeedStore.URLChange(replacement: nil),
    ]
    let denied = try #require(changes.keys.first)
    let credentials = SelectiveStore(storage: InMemoryCredentialStore(), deniedID: denied)
    for id in changes.keys {
      try credentials.savePassword("https://example.org/rss", for: id)
    }
    let store = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credentials, fileURL: fileBacked ? file : nil)
    try store.saveEncodedFeeds(Data("[]".utf8), urlChanges: changes)
    #expect(throws: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)) {
      try store.flush()
    }
    #expect(Set(credentials.storage.snapshot().keys) == [denied])
    #expect(Set(changes.filter { !$0.value.isCommitted }.keys) == [denied])
  }

  @Test("RSS replacement preserves distinct URL bytes across Unicode normalization forms")
  @MainActor
  func testRSSURLByteIdentity() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-url-bytes")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let credentials = InMemoryCredentialStore()
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: credentials, rssFileURL: file)
    let feed = RSSFeed(name: "Feed", redactedURLPreview: "")
    let original = "https://example.org/caf\u{e9}"
    let replacement = "https://example.org/cafe\u{301}"
    #expect(original == replacement)
    #expect(URL(string: original)?.absoluteString != URL(string: replacement)?.absoluteString)
    #expect(state.saveRSSFeed(feed, rawURL: original))
    try state.flushRSSFeeds()
    state.rssPreviewItemsByFeedID[feed.id] = [RSSFeedItem(title: "Previous")]
    #expect(state.saveRSSFeed(feed, rawURL: replacement))
    try state.flushRSSFeeds()
    #expect(state.rssPreviewItemsByFeedID[feed.id] == nil)
    let reopened = AppState(
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: credentials, rssFileURL: file)
    let stored = try #require(reopened.loadRSSFeedURL(for: feed.id))
    #expect(stored.utf8.elementsEqual(replacement.utf8))
  }

  @Test("RSSFeedStore records synchronous encoding errors and preserves concurrent write order")
  @MainActor
  func testRSSFeedStoreEncodingErrorAndConcurrentOrder() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-encode-concurrent")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-rss-concurrent-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("feeds.json", isDirectory: false)
    let store = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: InMemoryCredentialStore(),
      fileURL: fileURL
    )

    let validFeed = RSSFeed(
      name: "Valid",
      redactedURLPreview: "https://tracker.example.org/rss.xml"
    )
    try store.saveFeeds([validFeed])
    try store.flush()

    // Non-finite Date makes JSONEncoder fail synchronously; flush() must throw it too.
    var invalidFeed = validFeed
    invalidFeed.lastFetchedAt = Date(timeIntervalSinceReferenceDate: .nan)
    #expect(throws: (any Error).self) {
      try store.saveFeeds([invalidFeed])
    }
    #expect(throws: (any Error).self) {
      try store.flush()
    }

    // Concurrent writes from multiple tasks should succeed without losing the newest state.
    final class CounterBox: @unchecked Sendable {
      let lock = NSLock()
      var completed = 0
      func increment() {
        lock.lock()
        completed += 1
        lock.unlock()
      }
      func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return completed
      }
    }
    let counter = CounterBox()
    let lastIndex = 25
    for idx in 0...lastIndex {
      let feed = RSSFeed(
        name: "Concurrent-\(idx)",
        redactedURLPreview: "https://tracker.example.org/rss.xml"
      )
      try store.saveFeeds([feed]) { _ in
        counter.increment()
      }
    }
    await Self.waitUntil {
      counter.value() == lastIndex + 1
    }
    #expect(counter.value() == lastIndex + 1)
    try store.flush()
    let loaded = store.loadFeeds()
    #expect(loaded.count == 1)
    #expect(loaded.first?.name == "Concurrent-\(lastIndex)")

    // AppState synchronous encoding failure rolls back without leaving stale pending state
    // or poisoning flush().
    let credStore = InMemoryCredentialStore()
    let appState = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: credStore,
      rssFileURL: fileURL
    )
    #expect(!appState.saveRSSFeed(invalidFeed, rawURL: "https://tracker.example.org/bad.xml"))
    #expect(!appState.hasPendingRSSSave)
    #expect(appState.lastRSSPersistErrorMessage == nil)
    #expect(try credStore.loadPassword(for: invalidFeed.id) == nil)
    try appState.flushRSSFeeds()

    // In UserDefaults mode, synchronous Keychain save failure rolls back persisted metadata.
    let (udDefaults, udSuite) = try TestUserDefaults.makeIsolated(scope: "rss-ud-keychain-fail")
    defer { TestUserDefaults.cleanup(defaults: udDefaults, suiteName: udSuite) }
    let failingSaveCreds = InMemoryCredentialStore(
      forcedSaveError: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    let udState = AppState(
      userDefaults: udDefaults,
      autoStartPolling: false,
      rssCredentialStore: failingSaveCreds
    )
    let newFeed = RSSFeed(
      name: "Unpersisted",
      redactedURLPreview: ""
    )
    #expect(!udState.saveRSSFeed(newFeed, rawURL: "https://tracker.example.org/rss.xml"))
    #expect(udState.rssFeeds.isEmpty)
    #expect(udState.actionNotice?.style == .error)
    let reopened = AppState(
      userDefaults: udDefaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore()
    )
    #expect(reopened.rssFeeds.isEmpty)
  }

  @MainActor
  private static func waitUntil(
    timeoutSeconds: TimeInterval = 5,
    condition: @MainActor () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while !condition() && Date() < deadline {
      await Task.yield()
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
  }
}
