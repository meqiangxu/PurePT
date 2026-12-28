import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue311RSSHTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private final class Issue311QBRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var addAttempts = 0
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  var addCallCount: Int {
    lock.withLock { addAttempts }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if request.url?.path == "/api/v2/torrents/add" {
      lock.withLock { addAttempts += 1 }
    }
    return try await handler(request)
  }
}

private final class Issue311NotificationDeliverer: UserNotificationDelivering, @unchecked Sendable {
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

private func makeIssue311HTTPResponse(
  url: URL,
  statusCode: Int,
  contentType: String = "application/json"
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": contentType]
    )
  )
}

private func makeIssue311PrivateTorrentData(
  name: String = "Private.RSS.Fixture"
) throws -> (data: Data, infoHash: String) {
  let announce = "https://tracker.example.org/announce"
  let info =
    "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
    + "12:piece lengthi16384e6:pieces20:123456789012345678907:privatei1ee"
  let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
  let data = Data(root.utf8)
  let metadata = try TorrentFileParser.parse(data: data)
  let infoHash = try #require(metadata.infoHash)
  return (data, infoHash.lowercased())
}

@Suite("Issue #311 RSS & Watch Folder duplicate retry prevention", .serialized)
struct Issue311DuplicateRetryTests {
  @Test("RSS records confirmed qBittorrent duplicate once without retry or added notification")
  @MainActor
  func rssDuplicateRecordedOnceNoRetryNoNotification() async throws {
    let fixture = try makeIssue311PrivateTorrentData()
    let feedXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Issue 311 Feed</title>
          <item>
            <title>Private.RSS.Fixture</title>
            <guid>item-dup-311</guid>
            <link>https://tracker.example.org/download/311.torrent</link>
          </item>
        </channel>
      </rss>
      """

    let rssTransport = Issue311RSSHTTPTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix(".torrent") {
        return (
          fixture.data,
          try makeIssue311HTTPResponse(
            url: url,
            statusCode: 200,
            contentType: "application/x-bittorrent"
          )
        )
      }
      return (
        Data(feedXML.utf8),
        try makeIssue311HTTPResponse(url: url, statusCode: 200, contentType: "application/rss+xml")
      )
    }

    let rpcTransport = Issue311QBRPCTransport { request in
      let url = try #require(request.url)
      switch url.path {
      case "/api/v2/app/version":
        return (Data("v5.2.2".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      case "/api/v2/app/webapiVersion":
        return (Data("2.11.4".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      case "/api/v2/torrents/add":
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      case "/api/v2/torrents/info":
        let json = """
          [{
            "hash": "\(fixture.infoHash)",
            "infohash_v1": "\(fixture.infoHash)",
            "name": "Private.RSS.Fixture"
          }]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      default:
        return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
      }
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue311-rss-dup")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(
      name: "qB Issue 311",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let notifier = Issue311NotificationDeliverer()
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: notifier,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: rssTransport
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: 51413,
      utpEnabled: false,
      encryption: .required
    )

    var notificationSettings = NotificationSettings()
    notificationSettings.isEnabled = true
    notificationSettings.notifyOnRSSAutoAdd = true
    state.notificationSettings = notificationSettings

    let rule = RSSFilterRule(
      name: "Match Fixture",
      matchMode: .keywords,
      includePattern: "Private",
      addPaused: true
    )
    let feed = RSSFeed(
      name: "Issue 311 Feed",
      redactedURLPreview: "https://tracker.example.org/rss.xml",
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    try #require(state.saveRSSFeed(feed, rawURL: "https://tracker.example.org/rss.xml"))

    let firstPoll = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(firstPoll.matchedCount == 1)
    #expect(firstPoll.addedCount == 0)
    #expect(firstPoll.duplicateCount == 1)
    #expect(firstPoll.failedCount == 0)
    #expect(rpcTransport.addCallCount == 1)
    #expect(notifier.payloads.isEmpty)
    let seenAfterFirst = state.rssFeeds.first(where: { $0.id == feed.id })?.seenItemKeys ?? []
    #expect(seenAfterFirst.count == 1)

    let secondPoll = try #require(await state.pollRSSFeed(id: feed.id))
    #expect(secondPoll.matchedCount == 0)
    #expect(secondPoll.addedCount == 0)
    #expect(secondPoll.duplicateCount == 0)
    #expect(secondPoll.failedCount == 0)
    #expect(rpcTransport.addCallCount == 1)
    #expect(notifier.payloads.isEmpty)
    #expect(state.rssFeeds.first(where: { $0.id == feed.id })?.seenItemKeys == seenAfterFirst)
  }

  @Test("Watch folder does not retry confirmed qBittorrent duplicate")
  @MainActor
  func watchFolderConfirmedDuplicateDoesNotRetry() async throws {
    let fixture = try makeIssue311PrivateTorrentData(name: "Private.Watch.Fixture")
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue311-watch-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let torrentURL = tempDir.appendingPathComponent("Private.Watch.Fixture.torrent")
    try fixture.data.write(to: torrentURL)

    let rpcTransport = Issue311QBRPCTransport { request in
      let url = try #require(request.url)
      switch url.path {
      case "/api/v2/app/version":
        return (Data("v5.2.2".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      case "/api/v2/app/webapiVersion":
        return (Data("2.11.4".utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      case "/api/v2/torrents/add":
        return (
          Data("Conflict".utf8),
          try makeIssue311HTTPResponse(url: url, statusCode: 409, contentType: "text/plain")
        )
      case "/api/v2/torrents/info":
        let json = """
          [{
            "hash": "\(fixture.infoHash)",
            "infohash_v1": "\(fixture.infoHash)",
            "name": "Private.Watch.Fixture"
          }]
          """
        return (Data(json.utf8), try makeIssue311HTTPResponse(url: url, statusCode: 200))
      default:
        return (Data(), try makeIssue311HTTPResponse(url: url, statusCode: 404))
      }
    }

    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue311-watch-dup")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile(
      name: "qB Issue 311 Watch",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false,
      peerPort: 51413,
      utpEnabled: false,
      encryption: .required
    )
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: tempDir.path,
      importMode: .autoAdd,
      autoAddPaused: true,
      moveToTrashAfterImport: false
    )

    await state.handleWatchFolderDiscovered([torrentURL])

    #expect(rpcTransport.addCallCount == 1)
    #expect(state.pendingWatchImports.isEmpty)
  }
}
