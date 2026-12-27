import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue309MockHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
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

private final class Issue309MockRPCTransport: RPCTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var recordedMethods: [String] = []
  private let handler: Handler

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  var methods: [String] {
    lock.withLock { recordedMethods }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      lock.withLock {
        recordedMethods.append(json["method"] as? String ?? "")
      }
    }
    return try await handler(request)
  }
}

private final class Issue309FeedXMLState: @unchecked Sendable {
  private let lock = NSLock()
  private var xmlByHost: [String: String] = [:]

  func setXML(_ xml: String, forKey key: String) {
    lock.withLock { xmlByHost[key] = xml }
  }

  func xml(for url: URL?) -> String {
    guard let url else { return "" }
    return lock.withLock {
      if let byURL = xmlByHost[url.absoluteString] { return byURL }
      return xmlByHost[url.host ?? ""] ?? ""
    }
  }
}

@Suite("Issue #309 RSS Feed Replacement", .serialized)
struct Issue309RSSFeedReplacementTests {
  private static func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    ) ?? HTTPURLResponse()
  }

  private static func makeSessionJSON(ptSafe: Bool = true) -> Data {
    let payload: [String: Any] = [
      "result": "success",
      "arguments": [
        "version": "4.0.5",
        "rpc-version": 17,
        "dht-enabled": !ptSafe,
        "pex-enabled": !ptSafe,
        "lpd-enabled": !ptSafe,
      ],
    ]
    return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
  }

  private static func makeTorrentAddJSON(name: String = "Linux.ISO") -> Data {
    let payload: [String: Any] = [
      "result": "success",
      "arguments": [
        "torrent-added": [
          "id": 1,
          "hashString": "0123456789abcdef0123456789abcdef01234567",
          "name": name,
        ]
      ],
    ]
    return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
  }

  private static func makeRSSXML(items: [(title: String, guid: String, link: String)]) -> String {
    let entries = items.map { item in
      let escapedLink = item.link.replacingOccurrences(of: "&", with: "&amp;")
      return """
          <item>
            <title>\(item.title)</title>
            <guid isPermaLink="false">\(item.guid)</guid>
            <link>\(escapedLink)</link>
          </item>
        """
    }.joined(separator: "\n")
    return """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Test Feed</title>
      \(entries)
        </channel>
      </rss>
      """
  }

  private static func makeRPCTransport() -> Issue309MockRPCTransport {
    let localhostURL = URL(string: "http://localhost") ?? URL(fileURLWithPath: "/")
    return Issue309MockRPCTransport { request in
      let body = request.httpBody ?? Data()
      let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
      let method = json["method"] as? String ?? ""
      switch method {
      case "session-get":
        return (makeSessionJSON(ptSafe: true), makeHTTPResponse(url: localhostURL))
      case "torrent-add":
        return (makeTorrentAddJSON(), makeHTTPResponse(url: localhostURL))
      default:
        let empty =
          (try? JSONSerialization.data(
            withJSONObject: ["result": "success", "arguments": ["torrents": []]]
          )) ?? Data()
        return (empty, makeHTTPResponse(url: localhostURL))
      }
    }
  }

  @Test("Replacing a baselined feed resets history, survives reload, and baselines new items")
  @MainActor
  func testReplacingBaselinedFeedResetsHistoryAndBaselinesAfterReload() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue-309-replace")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue-309-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("rss-feeds-v1.json")
    let credStore = InMemoryCredentialStore()
    let xmlState = Issue309FeedXMLState()
    let alphaURL = "https://alpha.example.org/rss.xml?passkey=alpha111"
    let betaURL = "https://beta.example.org/new-feed.xml?passkey=beta222"

    let magnetAlpha = "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=LinuxAlpha"
    let magnetBetaOld =
      "magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb&dn=LinuxBetaOld"
    let magnetBetaNew =
      "magnet:?xt=urn:btih:cccccccccccccccccccccccccccccccccccccccc&dn=LinuxBetaNew"

    xmlState.setXML(
      Self.makeRSSXML(items: [("Linux Alpha 1", "alpha-1", magnetAlpha)]),
      forKey: "alpha.example.org"
    )
    xmlState.setXML(
      Self.makeRSSXML(items: [("Linux Beta Existing", "beta-old", magnetBetaOld)]),
      forKey: "beta.example.org"
    )

    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      return (Data(xmlState.xml(for: url).utf8), Self.makeHTTPResponse(url: url))
    }
    let rpc = Self.makeRPCTransport()

    let makeState: () -> AppState = {
      let state = AppState(
        transport: rpc,
        userDefaults: defaults,
        autoStartPolling: false,
        credentialStore: InMemoryCredentialStore(),
        rssCredentialStore: credStore,
        rssHTTPTransport: http,
        rssFileURL: fileURL,
        pushSecretStore: InMemoryCredentialStore(),
        transferHistoryStore: InMemoryTransferHistoryStore()
      )
      state.connectionState = .connected
      state.sessionConfig = SessionConfig(rpcVersion: 17)
      return state
    }

    let state = makeState()
    await state.waitForInitialRSSLoad()

    let rule = RSSFilterRule(name: "Linux Rule", includePattern: "Linux")
    let feed = RSSFeed(name: "My Feed", redactedURLPreview: "", rules: [rule])
    try #require(state.saveRSSFeed(feed, rawURL: alphaURL))

    // Complete initial baseline on alpha feed.
    let alphaBaseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(alphaBaseline.fetchedCount == 1)
    #expect(alphaBaseline.matchedCount == 0)
    #expect(alphaBaseline.addedCount == 0)
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.count == 1)
    #expect(state.rssFeeds[0].lastFetchedAt != nil)

    let previousRevision = state.rssFeedURLRevisions[feed.id]
    state.rssFeeds[0].lastErrorMessage = "stale error from alpha"
    state.rssPreviewItemsByFeedID[feed.id] = [RSSFeedItem(title: "Old Preview", guid: "prev-1")]

    // Replace feed URL with a different host and path while keeping rules.
    var replaced = state.rssFeeds[0]
    replaced.name = "My Replacement Feed"
    try #require(state.saveRSSFeed(replaced, rawURL: betaURL))

    let afterSave = try #require(state.rssFeeds.first(where: { $0.id == feed.id }))
    #expect(!afterSave.hasCompletedInitialBaseline)
    #expect(afterSave.seenItemKeys.isEmpty)
    #expect(afterSave.lastFetchedAt == nil)
    #expect(afterSave.lastErrorMessage == nil)
    #expect(afterSave.rules == [rule])
    #expect(state.rssPreviewItemsByFeedID[feed.id] == nil)
    #expect(state.rssFeedURLRevisions[feed.id] != previousRevision)

    try state.flushRSSFeeds()

    // Reload from disk into a fresh AppState and verify reset state survived persistence.
    let reloaded = makeState()
    await reloaded.waitForInitialRSSLoad()
    let reloadedFeed = try #require(reloaded.rssFeeds.first(where: { $0.id == feed.id }))
    #expect(!reloadedFeed.hasCompletedInitialBaseline)
    #expect(reloadedFeed.seenItemKeys.isEmpty)
    #expect(reloadedFeed.lastFetchedAt == nil)
    #expect(reloadedFeed.lastErrorMessage == nil)
    #expect(reloadedFeed.rules == [rule])
    #expect(reloadedFeed.name == "My Replacement Feed")

    // First poll on the replacement feed establishes a fresh baseline with zero auto-adds.
    let betaBaseline = try #require(await reloaded.pollRSSFeed(id: feed.id))
    #expect(betaBaseline.fetchedCount == 1)
    #expect(betaBaseline.matchedCount == 0)
    #expect(betaBaseline.addedCount == 0)
    #expect(!rpc.methods.contains("torrent-add"))
    #expect(reloaded.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(reloaded.rssFeeds[0].seenItemKeys.count == 1)

    // Subsequent poll keeps the baselined item seen and only adds the later new match.
    xmlState.setXML(
      Self.makeRSSXML(items: [
        ("Linux Beta Existing", "beta-old", magnetBetaOld),
        ("Linux Beta New", "beta-new", magnetBetaNew),
      ]),
      forKey: "beta.example.org"
    )
    let followUp = try #require(await reloaded.pollRSSFeed(id: feed.id))
    #expect(followUp.fetchedCount == 2)
    #expect(followUp.matchedCount == 1)
    #expect(followUp.addedCount == 1)
    #expect(rpc.methods.filter { $0 == "torrent-add" }.count == 1)
    #expect(reloaded.rssFeeds[0].seenItemKeys.count == 2)
  }

  @Test("Unchanged URL, name-only edit, and passkey rotation preserve baseline and history")
  @MainActor
  func testUnchangedURLAndNameOnlyEditPreserveHistory() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue-309-preserve")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let originalURL = "https://tracker.example.org/rss.php?passkey=oldsecret"
    let rotatedURL = "https://tracker.example.org/rss.php?passkey=newsecret"
    let magnet = "magnet:?xt=urn:btih:1111111111111111111111111111111111111111&dn=LinuxItem"
    let xml = Self.makeRSSXML(items: [("Linux Item", "item-1", magnet)])

    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
    }
    let state = AppState(
      transport: Self.makeRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(rpcVersion: 17)

    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux")
    let feed = RSSFeed(name: "Tracker", redactedURLPreview: "", rules: [rule])
    try #require(state.saveRSSFeed(feed, rawURL: originalURL))

    let baseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(baseline.addedCount == 0)
    let savedSeenKeys = state.rssFeeds[0].seenItemKeys
    let savedLastFetched = try #require(state.rssFeeds[0].lastFetchedAt)
    let savedRevision = state.rssFeedURLRevisions[feed.id]
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(savedSeenKeys.count == 1)

    // Name-only edit (nil rawURL) keeps history and revision intact.
    var renamed = state.rssFeeds[0]
    renamed.name = "Tracker Renamed"
    #expect(state.saveRSSFeed(renamed, rawURL: nil))
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys == savedSeenKeys)
    #expect(state.rssFeeds[0].lastFetchedAt == savedLastFetched)
    #expect(state.rssFeeds[0].rules == [rule])
    #expect(state.rssFeedURLRevisions[feed.id] == savedRevision)

    // Unchanged URL keeps history and revision intact.
    #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: originalURL))
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys == savedSeenKeys)
    #expect(state.rssFeeds[0].lastFetchedAt == savedLastFetched)
    #expect(state.rssFeedURLRevisions[feed.id] == savedRevision)

    // Same-source passkey rotation rotates URL revision and clears preview while keeping history.
    state.rssPreviewItemsByFeedID[feed.id] = [RSSFeedItem(title: "Preview", guid: "p1")]
    #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: rotatedURL))
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys == savedSeenKeys)
    #expect(state.rssFeeds[0].lastFetchedAt == savedLastFetched)
    #expect(state.rssPreviewItemsByFeedID[feed.id] == nil)
    #expect(state.rssFeedURLRevisions[feed.id] != savedRevision)
  }

  @Test("Changing a non-secret query parameter resets baseline and seen history")
  @MainActor
  func testChangingNonSecretQueryParameterResetsBaseline() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue-309-query")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let urlMovies = "https://tracker.example.org/rss.php?feed=movies&passkey=abc123"
    let urlLinux = "https://tracker.example.org/rss.php?feed=linux&passkey=abc123"
    let xml = Self.makeRSSXML(items: [
      ("Linux Distro", "item-1", "magnet:?xt=urn:btih:2222222222222222222222222222222222222222")
    ])
    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
    }
    let state = AppState(
      transport: Self.makeRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(rpcVersion: 17)

    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux")
    let feed = RSSFeed(name: "Tracker", redactedURLPreview: "", rules: [rule])
    try #require(state.saveRSSFeed(feed, rawURL: urlMovies))
    _ = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)

    #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: urlLinux))
    #expect(!state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(state.rssFeeds[0].lastFetchedAt == nil)
    #expect(state.rssFeeds[0].rules == [rule])
  }

  @Test("Replacing a feed source while a poll is in flight discards the stale response")
  @MainActor
  func testReplacingFeedSourceDiscardsInFlightPoll() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue-309-inflight")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let arrival = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let oldURL = "https://alpha.example.org/feed.xml"
    let newURL = "https://beta.example.org/feed.xml"
    let oldXML = Self.makeRSSXML(items: [
      ("Linux Stale", "stale-1", "magnet:?xt=urn:btih:3333333333333333333333333333333333333333")
    ])
    let newXML = Self.makeRSSXML(items: [
      ("Linux Fresh", "fresh-1", "magnet:?xt=urn:btih:4444444444444444444444444444444444444444")
    ])

    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      if url.host == "alpha.example.org" {
        arrival.continuation.yield()
        arrival.continuation.finish()
        for await _ in release.stream {}
        return (Data(oldXML.utf8), Self.makeHTTPResponse(url: url))
      }
      return (Data(newXML.utf8), Self.makeHTTPResponse(url: url))
    }
    let rpc = Self.makeRPCTransport()
    let state = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(rpcVersion: 17)

    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux")
    let feed = RSSFeed(name: "Feed", redactedURLPreview: "", rules: [rule])
    try #require(state.saveRSSFeed(feed, rawURL: oldURL))
    // Mark as previously baselined so a stale poll would otherwise attempt to add.
    state.rssFeeds[0].hasCompletedInitialBaseline = true
    state.rssFeeds[0].lastFetchedAt = Date(timeIntervalSince1970: 1_700_000_000)

    let inFlightTask = Task {
      defer { arrival.continuation.finish() }
      return await state.pollRSSFeed(id: feed.id)
    }
    for await _ in arrival.stream {}

    #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: newURL))
    #expect(!state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(state.rssFeeds[0].lastFetchedAt == nil)

    release.continuation.finish()
    let staleResult = await inFlightTask.value
    #expect(staleResult == nil)
    #expect(!state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(!rpc.methods.contains("torrent-add"))

    // Next poll fetches the new source and establishes a fresh baseline with zero adds.
    let freshBaseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(freshBaseline.fetchedCount == 1)
    #expect(freshBaseline.matchedCount == 0)
    #expect(freshBaseline.addedCount == 0)
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.count == 1)
    #expect(!rpc.methods.contains("torrent-add"))
  }

  @Test(
    "Replacing a feed whose differing component is redacted by redactTrackerURL resets baseline",
    arguments: [
      (
        "https://feeds.example.org/rss/550e8400-e29b-41d4-a716-446655440000",
        "https://feeds.example.org/rss/6ba7b810-9dad-11d1-80b4-00c04fd430c8"
      ),
      (
        "https://tracker.example.org/feeds/hd-movies-1080p-feed",
        "https://tracker.example.org/feeds/tv-shows-2160p-hdr"
      ),
      (
        "https://tracker.example.org/rss/0123456789abcdef/movies.xml",
        "https://tracker.example.org/rss/fedcba9876543210/movies.xml"
      ),
      (
        "https://tracker.example.org/announce/movies",
        "https://tracker.example.org/announce/linux"
      ),
      (
        "https://tracker.example.org/rss.xml?feed_token=movies",
        "https://tracker.example.org/rss.xml?feed_token=linux"
      ),
      (
        "https://tracker.example.org/rss.xml?feed_key=movies",
        "https://tracker.example.org/rss.xml?feed_key=linux"
      ),
      (
        "https://alice:pw1@feeds.example.org/private.xml",
        "https://bob:pw2@feeds.example.org/private.xml"
      ),
    ]
  )
  @MainActor
  func testReplacingFeedWithRedactionCollidingURLResetsBaseline(
    oldURL: String,
    newURL: String
  ) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue-309-redaction-collision")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let oldXML = Self.makeRSSXML(items: [
      ("Linux Old", "old-1", "magnet:?xt=urn:btih:5555555555555555555555555555555555555555")
    ])
    let newXML = Self.makeRSSXML(items: [
      ("Linux New", "new-1", "magnet:?xt=urn:btih:6666666666666666666666666666666666666666")
    ])
    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let body = url.absoluteString == newURL ? newXML : oldXML
      return (Data(body.utf8), Self.makeHTTPResponse(url: url))
    }
    let rpc = Self.makeRPCTransport()
    let state = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(rpcVersion: 17)

    let rule = RSSFilterRule(name: "Linux", includePattern: "Linux")
    let feed = RSSFeed(name: "Feed", redactedURLPreview: "", rules: [rule])
    try #require(state.saveRSSFeed(feed, rawURL: oldURL))
    let firstBaseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(firstBaseline.addedCount == 0)
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    let previousRevision = state.rssFeedURLRevisions[feed.id]

    try #require(state.saveRSSFeed(state.rssFeeds[0], rawURL: newURL))
    #expect(!state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(state.rssFeeds[0].lastFetchedAt == nil)
    #expect(state.rssFeeds[0].rules == [rule])
    #expect(state.rssFeedURLRevisions[feed.id] != previousRevision)

    let replacementBaseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(replacementBaseline.fetchedCount == 1)
    #expect(replacementBaseline.matchedCount == 0)
    #expect(replacementBaseline.addedCount == 0)
    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.count == 1)
    #expect(!rpc.methods.contains("torrent-add"))
  }

  @Test(
    "Saving an unchanged raw URL with an empty or legacy redactedURLPreview preserves history",
    arguments: ["", "https://tracker.example.org/rss.php?passkey=***"]
  )
  @MainActor
  func testUnchangedURLWithStalePreviewPreservesHistory(stalePreview: String) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue-309-stale-preview")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let rawURL = "https://tracker.example.org/rss.php?passkey=secretvalue"
    let xml = Self.makeRSSXML(items: [
      ("Linux Item", "item-1", "magnet:?xt=urn:btih:7777777777777777777777777777777777777777")
    ])
    let http = Issue309MockHTTPTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
    }
    let state = AppState(
      transport: Self.makeRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(rpcVersion: 17)

    let feed = RSSFeed(name: "Tracker", redactedURLPreview: "")
    try #require(state.saveRSSFeed(feed, rawURL: rawURL))
    let baseline = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(baseline.addedCount == 0)
    let savedSeenKeys = state.rssFeeds[0].seenItemKeys
    let savedLastFetched = try #require(state.rssFeeds[0].lastFetchedAt)
    let savedRevision = state.rssFeedURLRevisions[feed.id]

    // Simulate a feed loaded with an empty or legacy redactedURLPreview.
    state.rssFeeds[0].redactedURLPreview = stalePreview
    try #require(state.saveRSSFeed(state.rssFeeds[0], rawURL: rawURL))

    #expect(state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys == savedSeenKeys)
    #expect(state.rssFeeds[0].lastFetchedAt == savedLastFetched)
    #expect(state.rssFeedURLRevisions[feed.id] == savedRevision)
    #expect(state.rssFeeds[0].redactedURLPreview == SensitiveTextRedactor.redactTrackerURL(rawURL))
  }
}
