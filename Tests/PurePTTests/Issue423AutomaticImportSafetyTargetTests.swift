import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue423RPCTransport: RPCTransport, @unchecked Sendable {
  struct RecordedCall: Equatable, Sendable {
    let host: String
    let port: Int?
    let method: String
    let downloadDir: String?
  }

  private let lock = NSLock()
  private var calls: [RecordedCall] = []
  private var ptSafeByHost: [String: Bool]
  private var downloadDirByHost: [String: String]
  private var refuseEnforcementHosts: Set<String>
  private var gates: [String: AsyncStream<Void>] = [:]
  private var arrivals: [String: AsyncStream<Void>.Continuation] = [:]

  init(
    ptSafeByHost: [String: Bool],
    downloadDirByHost: [String: String] = [:],
    refuseEnforcementHosts: Set<String> = []
  ) {
    self.ptSafeByHost = ptSafeByHost
    self.downloadDirByHost = downloadDirByHost
    self.refuseEnforcementHosts = refuseEnforcementHosts
  }

  var recordedCalls: [RecordedCall] {
    lock.withLock { calls }
  }

  func calls(forHost host: String) -> [RecordedCall] {
    lock.withLock { calls.filter { $0.host == host } }
  }

  func resetCalls() {
    lock.withLock { calls.removeAll() }
  }

  func setPTSafe(_ safe: Bool, forHost host: String) {
    lock.withLock { ptSafeByHost[host] = safe }
  }

  func installGate(
    host: String,
    method: String
  ) -> (entered: AsyncStream<Void>, release: AsyncStream<Void>.Continuation) {
    let key = "\(host):\(method)"
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    lock.withLock {
      arrivals[key] = entered.continuation
      gates[key] = release.stream
    }
    return (entered.stream, release.continuation)
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let fallbackURL = URL(fileURLWithPath: "/transmission/rpc")
    let url = request.url ?? fallbackURL
    let host = url.host ?? ""
    let port = url.port
    var method = ""
    var downloadDir: String?
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    {
      method = json["method"] as? String ?? ""
      if let args = json["arguments"] as? [String: Any] {
        downloadDir = args["download-dir"] as? String
      }
    }

    let key = "\(host):\(method)"
    let (arrival, gateStream) = lock.withLock {
      () -> (AsyncStream<Void>.Continuation?, AsyncStream<Void>?) in
      calls.append(
        RecordedCall(host: host, port: port, method: method, downloadDir: downloadDir)
      )
      return (arrivals.removeValue(forKey: key), gates.removeValue(forKey: key))
    }
    if let gateStream {
      arrival?.yield()
      arrival?.finish()
      for await _ in gateStream {}
    }

    let isSafe = lock.withLock { ptSafeByHost[host] ?? true }
    let sessionDownloadDir = lock.withLock { downloadDirByHost[host] ?? "/data/default" }
    let refuses = lock.withLock { refuseEnforcementHosts.contains(host) }

    let responseJSON: String
    switch method {
    case "session-get":
      let unsafeFlag = isSafe ? "false" : "true"
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "download-dir": "\(sessionDownloadDir)",
            "dht-enabled": \(unsafeFlag),
            "pex-enabled": false,
            "lpd-enabled": false,
            "encryption": "required",
            "utp-enabled": true,
            "peer-port": 51413
          }
        }
        """
    case "session-set":
      if !refuses {
        lock.withLock { ptSafeByHost[host] = true }
      }
      responseJSON = #"{ "result": "success", "arguments": {} }"#
    case "torrent-get":
      responseJSON = #"{ "result": "success", "arguments": { "torrents": [] } }"#
    case "torrent-add":
      responseJSON = """
        {
          "result": "success",
          "arguments": {
            "torrent-added": {
              "id": 10,
              "hashString": "0123456789abcdef0123456789abcdef01234567",
              "name": "RoutedRelease"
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

private final class Issue423HTTPTransport: RSSHTTPTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try handler(request)
  }

  func download(for request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
    try await data(for: request)
  }
}

private final class Issue423TrashBox: @unchecked Sendable {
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
@Suite("Issue #423 — Run automatic import safety checks against the resolved daemon")
struct Issue423AutomaticImportSafetyTargetTests {
  private static let gateEntryTimeout: Duration = .seconds(30)

  private nonisolated static func makeMinimalTorrentData(
    name: String,
    announce: String
  ) -> Data {
    let info =
      "d6:lengthi1024e4:name\(name.utf8.count):\(name)"
      + "12:piece lengthi16384e6:pieces20:12345678901234567890e"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    return Data(root.utf8)
  }

  private static func makeTempTorrentFile(
    in dir: URL,
    name: String,
    announce: String
  ) throws -> URL {
    let file = dir.appendingPathComponent("\(name).torrent")
    try makeMinimalTorrentData(name: name, announce: announce).write(to: file)
    return file
  }

  private static func makeServers() -> (a: ServerProfile, b: ServerProfile) {
    let a = ServerProfile(
      name: "Server A", host: "a.example.org", port: 9091, engine: .transmission
    )
    let b = ServerProfile(
      name: "Server B",
      host: "b.example.org",
      port: 9092,
      downloadDirPresets: ["/data/site-b"],
      engine: .transmission
    )
    return (a, b)
  }

  private static func makeSiteBProfile(
    serverB: ServerProfile,
    unattendedOptIn: Bool
  ) -> TrackerProfile {
    var profile = TrackerProfile(
      displayName: "Site B",
      hostRules: [TrackerHostRule(host: "tracker.siteb.example")],
      labels: ["SiteB"]
    )
    profile = TrackerProfileEditorPolicy.selectServer(serverB.id, in: profile)
    profile = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-b", in: profile)
    if unattendedOptIn {
      let dest = TrackerProfileResolver.resolveDestination(for: profile, servers: [serverB])
      profile = TrackerProfileEditorPolicy.setUnattendedRouting(
        true, in: profile, destination: dest)
    }
    return profile
  }

  private static func makeAppState(
    profiles: [ServerProfile],
    selectedProfileID: UUID,
    defaults: UserDefaults,
    rpc: Issue423RPCTransport,
    http: Issue423HTTPTransport? = nil,
    trash: Issue423TrashBox? = nil
  ) -> AppState {
    AppState(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: http,
      trashFileHandler: { url in
        trash?.record(url)
        try? FileManager.default.removeItem(at: url)
      }
    )
  }

  private static func makeFeedXML(link: String, title: String = "SiteBRelease") -> Data {
    let escapedLink =
      link
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
    return Data(
      """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Feed</title>
        <item>
          <title>\(title)</title>
          <guid>\(title)</guid>
          <link>\(escapedLink)</link>
        </item>
      </channel></rss>
      """.utf8
    )
  }

  private nonisolated static func makeHTTPResponse(url: URL) throws -> HTTPURLResponse {
    try #require(
      HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
    )
  }

  enum SourceKind: CaseIterable, Sendable {
    case torrentHTTP
    case magnet
  }

  @Test(
    "RSS auto-add routes to healthy B without checking or mutating unsafe A",
    arguments: SourceKind.allCases
  )
  func rssRoutesToHealthyBWithoutTouchingUnsafeA(kind: SourceKind) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-rss-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      kind == .magnet
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
      : "https://example.org/siteb.torrent"
    let feedXML = Self.makeFeedXML(link: link)
    let torrentData = Self.makeMinimalTorrentData(
      name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      let body = url.path == "/feed" ? feedXML : torrentData
      return (body, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 1)
    #expect(result?.blockedCount == 0)
    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get", "torrent-add"])
  }

  @Test(
    "RSS held route does not inspect or mutate either unsafe daemon",
    arguments: SourceKind.allCases
  )
  func rssHeldRouteDoesNotTouchEitherDaemon(kind: SourceKind) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-rss-held")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      kind == .magnet
      ? "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
        + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
      : "https://example.org/siteb.torrent"
    let feedXML = Self.makeFeedXML(link: link)
    let torrentData = Self.makeMinimalTorrentData(
      name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      let body = url.path == "/feed" ? feedXML : torrentData
      return (body, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    // Missing unattended opt-in forces a routing hold.
    let heldSiteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: false)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: heldSiteB, labelsText: "SiteB")
    ).get()

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.recordedCalls.isEmpty)
  }

  @Test("Watch Folder routes to healthy B without checking or mutating unsafe A")
  func watchFolderRoutesToHealthyBWithoutTouchingUnsafeA() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-wf-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue423-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([fileB])
    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get", "torrent-add"])
    #expect(trash.urls == [fileB.standardizedFileURL])
    #expect(state.pendingWatchImports.isEmpty)
  }

  @Test("Watch Folder held route does not inspect or mutate either unsafe daemon")
  func watchFolderHeldRouteDoesNotTouchEitherDaemon() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-wf-held")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue423-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let heldSiteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: false)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: heldSiteB, labelsText: "SiteB")
    ).get()

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([fileB])
    #expect(rpc.recordedCalls.isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileB.path))
    #expect(state.pendingWatchImports.isEmpty)
  }

  @Test("Mixed Watch Folder batch holds A-bound file while importing B-bound file")
  func watchFolderMixedBatchImportsBWhileHoldingUnsafeA() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-wf-mixed")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue423-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileA1 = try Self.makeTempTorrentFile(
      in: dir, name: "FallbackA1", announce: "https://tracker.fallback.example/announce"
    )
    let fileA2 = try Self.makeTempTorrentFile(
      in: dir, name: "FallbackA2", announce: "https://tracker.fallback.example/announce"
    )
    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([fileA1, fileA2, fileB])
    // Fallback enforcement on A runs at most once per flush even with two A-bound files.
    #expect(
      rpc.calls(forHost: serverA.host).map(\.method) == [
        "session-get", "session-set", "session-get",
      ]
    )
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get", "torrent-add"])
    #expect(trash.urls == [fileB.standardizedFileURL])
    #expect(FileManager.default.fileExists(atPath: fileA1.path))
    #expect(FileManager.default.fileExists(atPath: fileA2.path))
    #expect(
      state.pendingWatchImports.map { $0.url.lastPathComponent } == [
        "FallbackA1.torrent", "FallbackA2.torrent",
      ]
    )
  }

  @Test("Refresh flushes pending B-bound Watch Folder import without double-enforcing A")
  func refreshFlushesBWithoutDoubleEnforcingUnsafeA() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-refresh-flush")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue423-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileA = try Self.makeTempTorrentFile(
      in: dir, name: "FallbackA", announce: "https://tracker.fallback.example/announce"
    )
    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .disconnected("Offline")

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([fileA, fileB])
    #expect(rpc.recordedCalls.isEmpty)

    await state.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let setCallsOnA = rpc.calls(forHost: serverA.host).filter { $0.method == "session-set" }
    #expect(setCallsOnA.count == 1)
    #expect(rpc.calls(forHost: serverA.host).filter { $0.method == "torrent-add" }.isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get", "torrent-add"])
    #expect(trash.urls == [fileB.standardizedFileURL])
    #expect(state.pendingWatchImports.map { $0.url.lastPathComponent } == ["FallbackA.torrent"])
  }

  @Test("RSS fallback route to unsafe A still enforces and blocks on A")
  func rssFallbackRouteStillBlocksOnUnsafeA() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-rss-a")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let feedXML = Self.makeFeedXML(link: "https://example.org/fallback.torrent", title: "Fallback")
    let torrentData = Self.makeMinimalTorrentData(
      name: "Fallback", announce: "https://tracker.fallback.example/announce"
    )
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      let body = url.path == "/feed" ? feedXML : torrentData
      return (body, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let rule = RSSFilterRule(name: "All", includePattern: "Fallback", addPaused: false)
    let feed = RSSFeed(
      name: "Fallback Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let result = await state.pollRSSFeed(id: feed.id)
    #expect(result?.addedCount == 0)
    #expect(result?.blockedCount == 1)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
    #expect(
      rpc.calls(forHost: serverA.host).map(\.method) == [
        "session-get", "session-set", "session-get",
      ]
    )
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
  }

  @Test("RSS cancels routed B add without touching A when rule is revoked during B safety check")
  func rssRevokedRuleDuringBSafetyCheckAbortsAdd() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-rss-cancel-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    state.deleteRSSRule(id: rule.id, fromFeedID: feed.id)
    gate.release.finish()

    let result = await pollTask.value
    #expect(result == nil)
    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  enum UnsafeBInterruption: CaseIterable, Sendable {
    case disableWatchFolder
    case editTargetB
    case holdTargetB
  }

  @Test(
    "Watch Folder aborts unsafe B enforcement when source or target changes during session-get",
    arguments: UnsafeBInterruption.allCases
  )
  func watchFolderAbortsUnsafeBEnforcementOnChange(
    interruption: UnsafeBInterruption
  ) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue423-wf-cancel-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue423-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let watchTask = Task { await state.handleWatchFolderDiscovered([fileB]) }
    defer {
      gate.release.finish()
      watchTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    switch interruption {
    case .disableWatchFolder:
      state.watchFolderSettings.isEnabled = false
    case .editTargetB:
      var edited = serverB
      edited.port = 9095
      state.updateProfile(edited)
    case .holdTargetB:
      state.restoreSafetyHold.heldProfileIDs.insert(serverB.id)
    }
    gate.release.finish()
    await watchTask.value

    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileB.path))
  }

  enum TrackerRoutingInterruption: CaseIterable, Sendable {
    case optOutTracker
    case removeTracker
    case changeTrackerPreset
    case retargetTrackerToC
  }

  @Test(
    "RSS aborts unsafe B enforcement and add when tracker routing changes during session-get",
    arguments: TrackerRoutingInterruption.allCases
  )
  func rssAbortsUnsafeBWhenTrackerRoutingChanges(
    interruption: TrackerRoutingInterruption
  ) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-rss-b-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    var (serverA, serverB) = Self.makeServers()
    serverB.downloadDirPresets = ["/data/site-b", "/data/site-b-alt"]
    let serverC = ServerProfile(
      name: "Server C",
      host: "c.example.org",
      port: 9093,
      downloadDirPresets: ["/data/site-c"],
      engine: .transmission
    )
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false, serverC.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB, serverC],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    #expect(savedSiteB.unattendedRoutingEnabled)

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    switch interruption {
    case .optOutTracker:
      var edited = savedSiteB
      edited.unattendedRoutingEnabled = false
      _ = try state.upsertTrackerProfile(edited).get()
    case .removeTracker:
      #expect(state.removeTrackerProfile(id: savedSiteB.id))
    case .changeTrackerPreset:
      var edited = savedSiteB
      edited.downloadDirectoryPreset = "/data/site-b-alt"
      _ = try state.upsertTrackerProfile(edited).get()
    case .retargetTrackerToC:
      var edited = TrackerProfileEditorPolicy.selectServer(serverC.id, in: savedSiteB)
      edited = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-c", in: edited)
      let destC = TrackerProfileResolver.resolveDestination(for: edited, servers: [serverC])
      edited = TrackerProfileEditorPolicy.setUnattendedRouting(
        true, in: edited, destination: destC
      )
      _ = try state.upsertTrackerProfile(edited).get()
    }
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 0)
    #expect(result?.blockedCount == 0)
    if interruption == .optOutTracker {
      #expect(result?.failedCount == 1)
    } else {
      #expect(result?.failedCount == 0)
    }
    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverC.host).isEmpty)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  @Test("RSS aborts healthy B add when tracker opts out during B session-get")
  func rssAbortsHealthyBAddWhenTrackerOptsOut() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-rss-healthy-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    var edited = savedSiteB
    edited.unattendedRoutingEnabled = false
    _ = try state.upsertTrackerProfile(edited).get()
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 0)
    #expect(result?.failedCount == 1)
    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  @Test(
    "Watch Folder aborts unsafe B enforcement when tracker routing changes during session-get",
    arguments: TrackerRoutingInterruption.allCases
  )
  func watchFolderAbortsUnsafeBWhenTrackerRoutingChanges(
    interruption: TrackerRoutingInterruption
  ) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-wf-b-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue453-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    var (serverA, serverB) = Self.makeServers()
    serverB.downloadDirPresets = ["/data/site-b", "/data/site-b-alt"]
    let serverC = ServerProfile(
      name: "Server C",
      host: "c.example.org",
      port: 9093,
      downloadDirPresets: ["/data/site-c"],
      engine: .transmission
    )
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false, serverC.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB, serverC],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    let savedSiteB = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()

    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let watchTask = Task { await state.handleWatchFolderDiscovered([fileB]) }
    defer {
      gate.release.finish()
      watchTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    switch interruption {
    case .optOutTracker:
      var edited = savedSiteB
      edited.unattendedRoutingEnabled = false
      _ = try state.upsertTrackerProfile(edited).get()
    case .removeTracker:
      #expect(state.removeTrackerProfile(id: savedSiteB.id))
    case .changeTrackerPreset:
      var edited = savedSiteB
      edited.downloadDirectoryPreset = "/data/site-b-alt"
      _ = try state.upsertTrackerProfile(edited).get()
    case .retargetTrackerToC:
      var edited = TrackerProfileEditorPolicy.selectServer(serverC.id, in: savedSiteB)
      edited = TrackerProfileEditorPolicy.selectDirectoryPreset("/data/site-c", in: edited)
      let destC = TrackerProfileResolver.resolveDestination(for: edited, servers: [serverC])
      edited = TrackerProfileEditorPolicy.setUnattendedRouting(
        true, in: edited, destination: destC
      )
      _ = try state.upsertTrackerProfile(edited).get()
    }
    gate.release.finish()
    await watchTask.value

    #expect(rpc.calls(forHost: serverA.host).isEmpty)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverC.host).isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileB.path))
    if interruption == .optOutTracker {
      #expect(state.pendingWatchImports.isEmpty)
      #expect(state.heldWatchImports.count == 1)
      #expect(
        state.heldWatchImports.first?.hold.reason
          == .unattendedOptInRequired(profileName: savedSiteB.displayName)
      )
    }
  }

  @Test("RSS aborts unsafe A enforcement when matching tracker profile targeting B is added")
  func rssAbortsUnsafeAWhenMatchingTrackerAdded() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-rss-a-added-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let gate = rpc.installGate(host: serverA.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 0)
    #expect(result?.blockedCount == 0)
    #expect(rpc.calls(forHost: serverA.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  @Test(
    "Watch Folder aborts unsafe A enforcement when matching tracker profile targeting B is added")
  func watchFolderAbortsUnsafeAWhenMatchingTrackerAdded() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-wf-a-added-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue453-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let gate = rpc.installGate(host: serverA.host, method: "session-get")
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let watchTask = Task { await state.handleWatchFolderDiscovered([fileB]) }
    defer {
      gate.release.finish()
      watchTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    gate.release.finish()
    await watchTask.value

    #expect(rpc.calls(forHost: serverA.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileB.path))
  }

  @Test(
    "RSS aborts prepareTorrentAdd enforcement on A when matching tracker added during session-get"
  )
  func rssAbortsPrepareTorrentAddOnAWhenMatchingTrackerAdded() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-rss-prep-a")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let gate = rpc.installGate(host: serverA.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    // Initially appears safe so verifyTargetSafetyIfNeeded delegates to prepareTorrentAdd.
    state.sessionConfig = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 0)
    #expect(result?.blockedCount == 0)
    #expect(rpc.calls(forHost: serverA.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  @Test(
    "Watch Folder aborts prepareTorrentAdd enforcement on A when matching tracker added"
  )
  func watchFolderAbortsPrepareTorrentAddOnAWhenMatchingTrackerAdded() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-wf-prep-a")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue453-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileB = try Self.makeTempTorrentFile(
      in: dir, name: "SiteBRelease", announce: "https://tracker.siteb.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let gate = rpc.installGate(host: serverA.host, method: "session-get")
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    // Initially appears safe so submitWatchedTorrent delegates to prepareTorrentAdd.
    state.sessionConfig = SessionConfig(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let watchTask = Task { await state.handleWatchFolderDiscovered([fileB]) }
    defer {
      gate.release.finish()
      watchTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    gate.release.finish()
    await watchTask.value

    #expect(rpc.calls(forHost: serverA.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileB.path))
  }

  @Test(
    "Watch Folder aborts unsafe A enforcement when watchFolderSettings changes during session-get"
  )
  func watchFolderAbortsWhenWatchFolderSettingsChangeDuringSessionGet() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-wf-settings-change")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue453-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fileA = try Self.makeTempTorrentFile(
      in: dir, name: "FallbackA", announce: "https://tracker.fallback.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true]
    )
    let gate = rpc.installGate(host: serverA.host, method: "session-get")
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddDownloadDir: "/data/initial",
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    let watchTask = Task { await state.handleWatchFolderDiscovered([fileA]) }
    defer {
      gate.release.finish()
      watchTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    state.watchFolderSettings.autoAddDownloadDir = "/data/../unsafe"
    gate.release.finish()
    await watchTask.value

    #expect(rpc.calls(forHost: serverA.host).map(\.method) == ["session-get"])
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
    #expect(trash.urls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fileA.path))
    #expect(state.heldWatchImports.count == 1)
    if case .unsafeDestination = state.heldWatchImports.first?.hold.reason {
      // expected
    } else {
      let reason = String(describing: state.heldWatchImports.first?.hold.reason)
      Issue.record("Expected unsafeDestination hold, got \(reason)")
    }
  }

  @Test(
    "addTorrentRouted enforces canEnforceSafety on non-selected server B even without canSubmit")
  func addTorrentRoutedEnforcesCanEnforceSafetyOnNonSelectedServer() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue453-routed-safety-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()
    let decision = state.resolveImportRouting(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.siteb.example"]
    )
    let plan = try #require(decision.plan)

    var wasBlocked = false
    do {
      _ = try await state.addTorrentRouted(
        plan: plan,
        filenameOrMagnet:
          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
          + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce",
        showSafetyWarning: false,
        canEnforceSafety: { false },
        canSubmit: nil
      )
    } catch is CancellationError {
      wasBlocked = true
    } catch TransmissionRPCError.profileChanged {
      wasBlocked = true
    }
    #expect(wasBlocked)
    #expect(rpc.recordedCalls.isEmpty)
  }

  @Test(
    "RSS blocks unpaused B add when PT Safe Mode is enabled during label-capability session-get"
  )
  func rssBlocksUnsafeBWhenPTSafeModeEnabledDuringLabelSessionGet() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue457-rss-b-unsafe")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = false
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    state.ptSafeModeEnabled = true
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 0)
    #expect(result?.blockedCount == 1)
    #expect(result?.failedCount == 0)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get"])
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
  }

  @Test(
    "RSS allows unpaused B add when PT Safe Mode turns on and label session-get is already safe"
  )
  func rssAllowsSafeBWhenPTSafeModeEnabledDuringLabelSessionGet() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue457-rss-b-safe")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: true],
      refuseEnforcementHosts: [serverA.host]
    )
    let gate = rpc.installGate(host: serverB.host, method: "session-get")

    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = false
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(dhtEnabled: true, pexEnabled: false, lpdEnabled: false)

    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "SiteB")
    ).get()

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Site B Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let pollTask = Task { await state.pollRSSFeed(id: feed.id) }
    defer {
      gate.release.finish()
      pollTask.cancel()
    }
    let enteredTask = Task { () -> Bool in
      var events = gate.entered.makeAsyncIterator()
      return await events.next() != nil
    }
    let timeoutTask = Task {
      try? await Task.sleep(for: Self.gateEntryTimeout)
      enteredTask.cancel()
    }
    let didEnter = await enteredTask.value
    timeoutTask.cancel()
    #expect(didEnter)

    state.ptSafeModeEnabled = true
    gate.release.finish()

    let result = await pollTask.value
    #expect(result?.addedCount == 1)
    #expect(result?.blockedCount == 0)
    #expect(result?.failedCount == 0)
    #expect(rpc.calls(forHost: serverB.host).map(\.method) == ["session-get", "torrent-add"])
  }

  @Test(
    "addTorrentRouted blocks unverified unlabeled B when PT Safe Mode turns on during canSubmit"
  )
  func addTorrentRoutedBlocksUnlabeledBWhenPTSafeModeEnabledDuringCanSubmit() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue457-routed-unlabeled-b")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc
    )
    state.ptSafeModeEnabled = false
    state.connectionState = .disconnected("Offline")
    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "")
    ).get()
    let decision = state.resolveImportRouting(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.siteb.example"]
    )
    let plan = try #require(decision.plan)
    #expect(plan.labels.isEmpty)

    var blockedError: PTSafeModeGuardError?
    do {
      _ = try await state.addTorrentRouted(
        plan: plan,
        filenameOrMagnet:
          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
          + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce",
        showSafetyWarning: true,
        canSubmit: { @MainActor in
          state.ptSafeModeEnabled = true
          return true
        }
      )
    } catch let error as PTSafeModeGuardError {
      blockedError = error
    }
    #expect(blockedError == .blockedAdd(unsafeProtocols: []))
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
  }

  @Test(
    "addTorrentRouted blocks unlabeled B when PT Safe Mode turns on inside addTorrent canSubmit"
  )
  func addTorrentRoutedBlocksUnlabeledBWhenPTSafeModeEnabledInsideAddTorrentCanSubmit() async throws
  {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue457-routed-dispatch-can-submit-b"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: false, serverB.host: false]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc
    )
    state.ptSafeModeEnabled = false
    state.connectionState = .disconnected("Offline")
    let siteB = Self.makeSiteBProfile(serverB: serverB, unattendedOptIn: true)
    _ = try state.upsertTrackerProfile(
      TrackerProfileEditorPolicy.makeDraft(from: siteB, labelsText: "")
    ).get()
    let decision = state.resolveImportRouting(
      entryPoint: .rssAutoAdd,
      trackerInputs: ["tracker.siteb.example"]
    )
    let plan = try #require(decision.plan)
    #expect(plan.labels.isEmpty)

    var canSubmitCalls = 0
    var blockedError: PTSafeModeGuardError?
    do {
      _ = try await state.addTorrentRouted(
        plan: plan,
        filenameOrMagnet:
          "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
          + "&tr=https%3A%2F%2Ftracker.siteb.example%2Fannounce",
        showSafetyWarning: true,
        canSubmit: { @MainActor in
          canSubmitCalls += 1
          if canSubmitCalls == 2 {
            state.ptSafeModeEnabled = true
          }
          return true
        }
      )
    } catch let error as PTSafeModeGuardError {
      blockedError = error
    }
    #expect(canSubmitCalls == 2)
    #expect(blockedError == .blockedAdd(unsafeProtocols: []))
    #expect(rpc.calls(forHost: serverB.host).isEmpty)
  }

  @Test(
    "Watch Folder rejects stale cached session default when preflight returns new default",
    arguments: [false, true]
  )
  func watchFolderRejectsStaleCachedSessionDefault(cachedSessionSafe: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue492-wf-stale-session-default"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PurePT-Issue492-\(UUID().uuidString)", isDirectory: true
    )
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try Self.makeTempTorrentFile(
      in: dir, name: "DefaultDirRelease", announce: "https://tracker.unmatched.example/announce"
    )
    let (serverA, serverB) = Self.makeServers()
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: true, serverB.host: true],
      downloadDirByHost: [serverA.host: "/new"]
    )
    let trash = Issue423TrashBox()
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      trash: trash
    )
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      downloadDir: "/old",
      dhtEnabled: !cachedSessionSafe,
      pexEnabled: false,
      lpdEnabled: false
    )
    state.watchFolderSettings = WatchFolderSettings(
      isEnabled: true,
      folderPath: dir.path,
      importMode: .autoAdd,
      autoAddDownloadDir: "",
      autoAddPaused: false,
      moveToTrashAfterImport: true
    )

    await state.handleWatchFolderDiscovered([file])

    let firstCalls = rpc.calls(forHost: serverA.host)
    #expect(firstCalls.allSatisfy { $0.downloadDir != "/old" })
    #expect(firstCalls.filter { $0.method == "torrent-add" }.isEmpty)
    #expect(state.sessionConfig?.downloadDir == "/new")
    #expect(state.pendingWatchImports.count == 1)
    #expect(trash.urls.isEmpty)

    await state.flushPendingAutoAddTorrentsIfNeeded()

    let allCalls = rpc.calls(forHost: serverA.host)
    #expect(allCalls.allSatisfy { $0.downloadDir != "/old" })
    let addCalls = allCalls.filter { $0.method == "torrent-add" }
    #expect(addCalls.count == 1)
    #expect(addCalls.first?.downloadDir == "/new")
    #expect(state.pendingWatchImports.isEmpty)
  }

  @Test("RSS rejects stale cached session default when preflight returns new default")
  func rssRejectsStaleCachedSessionDefault() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue492-rss-stale-session-default"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let (serverA, serverB) = Self.makeServers()
    let link =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2Ftracker.unmatched.example%2Fannounce"
    let feedXML = Self.makeFeedXML(link: link)
    let http = Issue423HTTPTransport { request in
      let url = try #require(request.url)
      return (feedXML, try Self.makeHTTPResponse(url: url))
    }
    let rpc = Issue423RPCTransport(
      ptSafeByHost: [serverA.host: true, serverB.host: true],
      downloadDirByHost: [serverA.host: "/new"]
    )
    let state = Self.makeAppState(
      profiles: [serverA, serverB],
      selectedProfileID: serverA.id,
      defaults: defaults,
      rpc: rpc,
      http: http
    )
    await state.waitForInitialRSSLoad()
    state.ptSafeModeEnabled = true
    state.connectionState = .connected
    state.sessionConfig = SessionConfig(
      downloadDir: "/old",
      dhtEnabled: true,
      pexEnabled: false,
      lpdEnabled: false
    )

    let rule = RSSFilterRule(name: "All", includePattern: "SiteB", addPaused: false)
    let feed = RSSFeed(
      name: "Default Dir Feed",
      redactedURLPreview: "https://example.org/feed",
      isEnabled: true,
      rules: [rule],
      hasCompletedInitialBaseline: true
    )
    #expect(state.saveRSSFeed(feed, rawURL: "https://example.org/feed"))

    let firstResult = await state.pollRSSFeed(id: feed.id)
    #expect(firstResult?.addedCount == 0)
    let firstCalls = rpc.calls(forHost: serverA.host)
    #expect(firstCalls.allSatisfy { $0.downloadDir != "/old" })
    #expect(firstCalls.filter { $0.method == "torrent-add" }.isEmpty)
    #expect(state.sessionConfig?.downloadDir == "/new")
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)

    let secondResult = await state.pollRSSFeed(id: feed.id)
    #expect(secondResult?.addedCount == 1)
    let allCalls = rpc.calls(forHost: serverA.host)
    #expect(allCalls.allSatisfy { $0.downloadDir != "/old" })
    let addCalls = allCalls.filter { $0.method == "torrent-add" }
    #expect(addCalls.count == 1)
    #expect(addCalls.first?.downloadDir == "/new")
  }
}
