import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue414RPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Sendable {
    let host: String
    let method: String
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  var addCount: Int {
    recordedCalls.filter { $0.method == "torrent-add" }.count
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let fallbackURL = URL(fileURLWithPath: "/transmission/rpc")
    let url = request.url ?? fallbackURL
    let host = url.host ?? ""
    var method = ""
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let m = json["method"] as? String
    {
      method = m
    }
    lock.withLock { calls.append(RecordedCall(host: host, method: method)) }

    let responseJSON: String
    switch method {
    case "session-get":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "download-dir": "/Volumes/PT/Downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
            "encryption": "required",
            "utp-enabled": true,
            "peer-port": 51413
          }
        }
        """
    case "torrent-get":
      responseJSON = """
        { "result": "success", "arguments": { "torrents": [] } }
        """
    case "torrent-add":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 1,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
              "name": "Sample"
            }
          }
        }
        """
    default:
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    }

    let response =
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["X-Transmission-Session-Id": "sid-test"]
      ) ?? HTTPURLResponse()
    return (Data(responseJSON.utf8), response)
  }
}

private final class Issue414HTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []
  private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  var requestedURLs: [URL] {
    lock.withLock { urls }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let url = request.url {
      lock.withLock { urls.append(url) }
    }
    return try handler(request)
  }

  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

private final class Issue414TrashBox: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [URL] = []

  func record(_ url: URL) {
    lock.withLock { items.append(url) }
  }

  var urls: [URL] {
    lock.withLock { items }
  }
}

@MainActor
@Suite("Issue #414 — Hold unattended imports when tracker profiles are unreadable")
struct Issue414UnreadableTrackerProfilesTests {
  private nonisolated static func makeMinimalTorrentData(
    name: String = "Ubuntu.24.04",
    announce: String = "https://tracker-b.example.org/announce"
  ) -> Data {
    let info =
      "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
      + "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeTempTorrentFile(name: String) throws -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue414-\(UUID().uuidString)",
      isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("\(name).torrent")
    try makeMinimalTorrentData(name: name).write(to: file)
    return (dir, file)
  }

  @Test(
    "RSS auto-add holds magnet and HTTP items when stored tracker profiles are malformed",
    arguments: [true, false]
  )
  func rssAutoAddHoldsWhenTrackerProfilesMalformed(useMagnet: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-rss-bad")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let corrupt = Data("not-valid-tracker-profiles-json".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)

    let link =
      useMagnet
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        + "&amp;tr=https%3A%2F%2Ftracker-b.example.org%2Fannounce"
      : "https://example.org/release.torrent"
    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title><link>\(link)</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      let data = url.path == "/feed" ? Data(xml.utf8) : Self.makeMinimalTorrentData()
      return (data, response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let rpc = Issue414RPCTransport()
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Site B",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.addCount == 0)
    #expect(http.requestedURLs.map(\.path) == ["/feed"])
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)

    let expectedReason = ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription
    #expect(state.rssFeeds[0].lastErrorMessage?.contains(expectedReason) == true)
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message == expectedReason)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
  }

  @Test("RSS auto-add holds when stored tracker profiles have wrong value type")
  func rssAutoAddHoldsWhenTrackerProfilesWrongType() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-rss-type")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    defaults.set("not-data", forKey: AppPersistenceKeys.trackerProfiles)
    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title>
      <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      return (Data(xml.utf8), response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let rpc = Issue414RPCTransport()
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.addCount == 0)
    #expect(defaults.string(forKey: AppPersistenceKeys.trackerProfiles) == "not-data")
  }

  @Test("Watch Folder auto-add holds when stored tracker profiles are malformed")
  func watchFolderHoldsWhenTrackerProfilesMalformed() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue414-wf-bad")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let corrupt = Data("{bad json".utf8)
    defaults.set(corrupt, forKey: AppPersistenceKeys.trackerProfiles)

    let (dir, file) = try Self.makeTempTorrentFile(name: "SiteBRelease")
    defer { try? FileManager.default.removeItem(at: dir) }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "b.example.org", port: 9092)
    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let state = AppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      trashFileHandler: { url in trashed.record(url) }
    )
    #expect(state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])

    #expect(rpc.addCount == 0)
    #expect(trashed.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(state.pendingWatchImports.isEmpty)

    let expectedReason = ImportRoutingHoldReason.unreadableTrackerProfiles.localizedDescription
    #expect(state.actionNotice?.style == .warning)
    #expect(state.actionNotice?.message.contains(expectedReason) == true)
    #expect(defaults.data(forKey: AppPersistenceKeys.trackerProfiles) == corrupt)
  }

  @Test(
    "Genuinely empty tracker profiles still fall back normally for RSS and Watch Folder",
    arguments: [false, true]
  )
  func emptyTrackerProfilesFallbackNormally(storeEmptyArray: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue414-empty-\(storeEmptyArray)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    if storeEmptyArray {
      defaults.set(Data("[]".utf8), forKey: AppPersistenceKeys.trackerProfiles)
    }

    let (dir, file) = try Self.makeTempTorrentFile(name: "NormalFallback")
    defer { try? FileManager.default.removeItem(at: dir) }

    let xml = """
      <rss version="2.0"><channel><item><title>Ubuntu.24.04</title>
      <link>magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567</link>
      </item></channel></rss>
      """
    let http = Issue414HTTPTransport { request in
      let url = try #require(request.url)
      let response = try #require(
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )
      )
      return (Data(xml.utf8), response)
    }

    let serverA = ServerProfile(name: "Server A", host: "a.example.org", port: 9091)
    let rpc = Issue414RPCTransport()
    let trashed = Issue414TrashBox()
    let state = AppState(
      profiles: [serverA],
      selectedProfileID: serverA.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http,
      trashFileHandler: { url in trashed.record(url) }
    )
    #expect(!state.trackerProfilesUnreadable)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let rule = RSSFilterRule(
      name: "All", isEnabled: true, matchMode: .regex, includePattern: ".*", addPaused: false
    )
    let feed = RSSFeed(
      name: "Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let rssResult = await state.pollRSSFeed(id: feed.id)
    #expect(rssResult?.addedCount == 1)
    #expect(rpc.addCount == 1)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )
    await state.handleWatchFolderDiscovered([file])
    #expect(rpc.addCount == 2)
    #expect(trashed.urls == [file.standardizedFileURL])
  }
}
