import Darwin
import Foundation
import PurePTCore
import Testing

@testable import PurePT

private final class Issue269OffMainFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var observedFlags: [Bool] = []

  func recordCurrentThread() {
    let isOffMain = pthread_main_np() == 0
    lock.withLock { observedFlags.append(isOffMain) }
  }

  var allOffMain: Bool {
    lock.withLock { !observedFlags.isEmpty && observedFlags.allSatisfy { $0 } }
  }

  var count: Int {
    lock.withLock { observedFlags.count }
  }
}

private final class Issue269MockRSSTransport: RSSHTTPTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private final class Issue269MockRPCTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private final class Issue269NoopNotifier: UserNotificationDelivering, @unchecked Sendable {
  func authorizationStatus() async -> NotificationAuthorizationState { .denied }
  func requestAuthorization() async throws -> Bool { false }
  func deliver(_ payload: AppNotificationPayload) async {}
}

@Suite("Issue #269 async offloads for FleetOverviewView, RSS poll, and collision checks")
struct Issue269AsyncOffloadTests {
  private static func makeHTTPResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    )
    if let response {
      return response
    }
    return HTTPURLResponse()
  }

  private static func makeSessionJSON() -> Data {
    let payload = """
      {"result":"success","arguments":{
        "version":"4.0.5",
        "rpc-version":17,
        "download-dir":"/downloads",
        "dht-enabled":false,
        "pex-enabled":false,
        "lpd-enabled":false,
        "alt-speed-enabled":false,
        "alt-speed-down":500,
        "alt-speed-up":200
      }}
      """
    return Data(payload.utf8)
  }

  private static func makeMinimalTorrentBytes(name: String) -> Data {
    let announce = "https://tracker.example.org/announce"
    let pieceHash = Data(repeating: 0xAB, count: 20)
    var data = Data()
    data.append(Data("d8:announce\(announce.utf8.count):\(announce)4:info".utf8))
    data.append(Data("d6:lengthi1024e4:name\(name.utf8.count):\(name)".utf8))
    data.append(Data("12:piece lengthi16384e6:pieces20:".utf8))
    data.append(pieceHash)
    data.append(Data("ee".utf8))
    return data
  }

  private static func makeTorrent(
    id: String,
    name: String,
    downloadDir: String = "/downloads",
    totalSize: Int64 = 1_000_000
  ) -> Torrent {
    Torrent(
      id: TorrentID(id),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: totalSize,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 100,
      uploadRatio: 1.0,
      uploadedEver: totalSize,
      downloadedEver: totalSize,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: downloadDir,
      addedDate: 0,
      hashString: id
    )
  }

  @MainActor
  @Test("FleetOverviewView async search excludes non-torrents, caps at 80, and runs off main actor")
  func fleetOverviewSearchRunsOffMainAndCapsResults() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i269-fleet-search")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let primary = ServerProfile(name: "Primary", host: "127.0.0.1", port: 9091)
    let secondary = ServerProfile(
      name: "NAS", host: "127.0.0.2", port: 9091, fleetMonitoringEnabled: true
    )
    let state = AppState(
      profiles: [primary, secondary],
      selectedProfileID: primary.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    let torrents = (0..<120).map { idx in
      Self.makeTorrent(id: "t-\(idx)", name: "Linux.Release.\(idx).ISO")
    }
    state.applyDeltaTorrentsForTesting(torrents, changedTorrents: torrents, removedIDs: [])
    state.isFleetOverviewActive = true

    let key = QuickSwitcherRequestKey.current(
      in: state,
      query: "Linux",
      serverFilterID: nil,
      errorsOnly: false
    )
    let input = state.makeFleetSearchInput(serverFilterID: nil)
    let computed = try #require(
      FleetOverviewView.computeTorrentMatches(key: key, input: input)
    )
    #expect(computed.entries.count == FleetOverviewView.searchResultLimit)
    #expect(
      computed.entries.allSatisfy { entry in
        if case .torrent = entry { return true }
        return false
      }
    )

    let coordinator = QuickSwitcherSearchCoordinator()
    // Exercise the default off-main runner path (runner: nil).
    await FleetOverviewView.performFleetSearch(
      coordinator: coordinator,
      key: key,
      appState: state,
      debounceNanoseconds: 0,
      isCurrent: { state.isFleetOverviewActive }
    )

    #expect(coordinator.publishedKey == key)
    #expect(coordinator.entries.count == FleetOverviewView.searchResultLimit)
    #expect(
      coordinator.entries.allSatisfy { entry in
        if case .torrent = entry { return true }
        return false
      }
    )
    #expect(state.activeFleetSummaryBuildCountForTesting == 0)
    let nextInput = state.makeFleetSearchInput(serverFilterID: nil)
    #expect(nextInput.activeSummaries?.count == torrents.count)
    #expect(nextInput.activeTorrents == nil)

    // Verify a cancelled search using the default runner does not overwrite publishedKey.
    let cancelledKey = QuickSwitcherRequestKey(
      query: "cancelled", serverFilterID: nil, errorsOnly: false, revision: key.revision &+ 1
    )
    let cancelledTask = Task { @MainActor in
      withUnsafeCurrentTask { task in task?.cancel() }
      await FleetOverviewView.performFleetSearch(
        coordinator: coordinator,
        key: cancelledKey,
        appState: state,
        debounceNanoseconds: 0,
        isCurrent: { state.isFleetOverviewActive }
      )
    }
    await cancelledTask.value
    #expect(coordinator.publishedKey == key)
  }

  @MainActor
  @Test("FleetOverviewView async search rejects stale results when superseded or inactive")
  func fleetOverviewSearchRejectsStaleResults() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i269-fleet-stale")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.isFleetOverviewActive = true
    let coordinator = QuickSwitcherSearchCoordinator()

    let oldKey = QuickSwitcherRequestKey(
      query: "old", serverFilterID: nil, errorsOnly: false, revision: 1
    )
    let newKey = QuickSwitcherRequestKey(
      query: "new", serverFilterID: nil, errorsOnly: false, revision: 1
    )

    let oldEntered = AsyncStream<Void>.makeStream()
    let releaseOld = AsyncStream<Void>.makeStream()

    let oldTask = Task { @MainActor in
      await FleetOverviewView.performFleetSearch(
        coordinator: coordinator,
        key: oldKey,
        appState: state,
        debounceNanoseconds: 0,
        isCurrent: { state.isFleetOverviewActive },
        runner: { _, _ in
          oldEntered.continuation.yield()
          oldEntered.continuation.finish()
          for await _ in releaseOld.stream { break }
          let summary = FleetTorrentSummary(torrent: Self.makeTorrent(id: "old", name: "Old"))
          return QuickSwitcherSearchResult(
            entries: [
              .torrent(
                FleetSearchMatch(
                  profileID: profile.id,
                  profileName: profile.name,
                  torrent: summary,
                  matchedField: .name,
                  score: 500
                )
              )
            ],
            aggregate: .empty,
            builtActiveSummaries: nil
          )
        }
      )
    }

    for await _ in oldEntered.stream { break }

    await FleetOverviewView.performFleetSearch(
      coordinator: coordinator,
      key: newKey,
      appState: state,
      debounceNanoseconds: 0,
      isCurrent: { state.isFleetOverviewActive },
      runner: { _, _ in
        let summary = FleetTorrentSummary(torrent: Self.makeTorrent(id: "new", name: "New"))
        return QuickSwitcherSearchResult(
          entries: [
            .torrent(
              FleetSearchMatch(
                profileID: profile.id,
                profileName: profile.name,
                torrent: summary,
                matchedField: .name,
                score: 600
              )
            )
          ],
          aggregate: .empty,
          builtActiveSummaries: nil
        )
      }
    )

    releaseOld.continuation.yield()
    releaseOld.continuation.finish()
    await oldTask.value

    #expect(coordinator.publishedKey == newKey)
    #expect(coordinator.entries.count == 1)
    #expect(coordinator.entries.first?.id.contains("new") == true)

    // Leaving FleetOverviewView rejects any subsequent in-flight result.
    let inactiveKey = QuickSwitcherRequestKey(
      query: "inactive", serverFilterID: nil, errorsOnly: false, revision: 2
    )
    state.isFleetOverviewActive = false
    await FleetOverviewView.performFleetSearch(
      coordinator: coordinator,
      key: inactiveKey,
      appState: state,
      debounceNanoseconds: 0,
      isCurrent: { state.isFleetOverviewActive }
    )
    #expect(coordinator.publishedKey == newKey)
  }

  @MainActor
  @Test("RSS off-main rule evaluation and precompiled cache avoid recompiling unchanged rule sets")
  func rssOffMainEvaluationAndCompiledRuleCache() async throws {
    let rules = [
      RSSFilterRule(
        name: "Regex 4K",
        matchMode: .regex,
        includePattern: #"\b2160p\b"#,
        excludePattern: #"\bCAM\b"#,
        downloadDir: "/downloads/4k"
      )
    ]
    let items = [
      RSSFeedItem(
        id: "item-1", title: "Movie.2026.2160p.WEB-DL", downloadURL: "https://example.org/1.torrent"
      ),
      RSSFeedItem(
        id: "item-2", title: "Movie.2026.2160p.CAM", downloadURL: "https://example.org/2.torrent"),
      RSSFeedItem(
        id: "item-3", title: "Movie.2026.1080p.WEB-DL", downloadURL: "https://example.org/3.torrent"
      ),
    ]

    let evalOffMain = Issue269OffMainFlag()
    let (evaluations, compiled) = await AppState.evaluateRSSItemsOffMainActor(
      items: items,
      rules: rules,
      seenKeys: ["item-2"],
      onEvaluated: { evalOffMain.recordCurrentThread() }
    )
    #expect(evalOffMain.allOffMain)
    #expect(evaluations.count == 3)
    #expect(evaluations[0].matchedRule?.id == rules[0].id)
    #expect(evaluations[1].matchedRule == nil)
    #expect(evaluations[1].isSeen)
    #expect(evaluations[2].matchedRule == nil)

    let cache = AppState.RSSCompiledRuleCache()
    cache.update(rules: rules, compiled: compiled)
    #expect(cache.compileCountForTesting == 1)
    _ = cache.compiledRules(for: rules)
    _ = cache.compiledRules(for: rules)
    #expect(cache.compileCountForTesting == 1)

    let renamed = [
      RSSFilterRule(
        id: rules[0].id,
        name: "Regex 4K Renamed",
        matchMode: .regex,
        includePattern: rules[0].includePattern,
        excludePattern: rules[0].excludePattern,
        downloadDir: rules[0].downloadDir
      )
    ]
    let recheckOffMain = Issue269OffMainFlag()
    let (winner, renamedCompiled) = await AppState.resolveRSSCurrentRuleOffMainActor(
      for: items[0],
      rules: renamed,
      cachedCompiled: cache.cachedCompiledRules(for: renamed),
      onEvaluated: { recheckOffMain.recordCurrentThread() }
    )
    #expect(recheckOffMain.allOffMain)
    #expect(winner?.name == "Regex 4K Renamed")

    cache.update(rules: renamed, compiled: renamedCompiled)
    #expect(cache.compileCountForTesting == 2)
    _ = cache.compiledRules(for: renamed)
    #expect(cache.compileCountForTesting == 2)
  }

  @MainActor
  @Test("pollRSSFeed preserves matches when a regex rule is renamed while items are being added")
  func pollRSSFeedHandlesInFlightRuleRename() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i269-rss-poll-rename")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    final class PollStateBox: @unchecked Sendable {
      private let lock = NSLock()
      private var secondBatch = false
      var isSecondBatch: Bool {
        get { lock.withLock { secondBatch } }
        set { lock.withLock { secondBatch = newValue } }
      }
    }

    let box = PollStateBox()
    let torrentBytes = Self.makeMinimalTorrentBytes(name: "Show.2160p.mkv")
    let baselineXML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Feed</title>
        <item>
          <title>Baseline.1080p</title>
          <guid>base-1</guid>
          <link>https://tracker.example.org/download/base-1.torrent</link>
        </item>
      </channel></rss>
      """
    let batch2XML = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Feed</title>
        <item>
          <title>Show.S01E01.2160p.WEB-DL</title>
          <guid>ep-1</guid>
          <link>https://tracker.example.org/download/ep-1.torrent</link>
        </item>
      </channel></rss>
      """

    let renameStarted = AsyncStream<Void>.makeStream()
    let allowDownloadFinish = AsyncStream<Void>.makeStream()

    let rssTransport = Issue269MockRSSTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      if url.path.contains("rss.php") {
        let xml = box.isSecondBatch ? batch2XML : baselineXML
        return (Data(xml.utf8), Self.makeHTTPResponse(url: url))
      }
      if url.path.contains("ep-1.torrent") {
        renameStarted.continuation.yield()
        renameStarted.continuation.finish()
        for await _ in allowDownloadFinish.stream { break }
      }
      return (torrentBytes, Self.makeHTTPResponse(url: url))
    }

    let rpcTransport = Issue269MockRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let body =
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        ?? [:]
      let method = body["method"] as? String ?? ""
      switch method {
      case "session-get":
        return (Self.makeSessionJSON(), Self.makeHTTPResponse(url: url))
      case "torrent-add":
        let payload =
          #"{"result":"success","arguments":{"torrent-added":"#
          + #"{"id":42,"name":"Show.2160p.mkv","hashString":"deadbeef"}}}"#
        return (Data(payload.utf8), Self.makeHTTPResponse(url: url))
      default:
        return (
          Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8),
          Self.makeHTTPResponse(url: url)
        )
      }
    }

    let appState = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: Issue269NoopNotifier(),
      rssCredentialStore: InMemoryCredentialStore(),
      rssHTTPTransport: rssTransport
    )
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)

    let rule = RSSFilterRule(
      name: "Regex 4K",
      matchMode: .regex,
      includePattern: #"\b2160p\b"#,
      downloadDir: "/downloads/4k"
    )
    let feed = RSSFeed(
      name: "Test Feed",
      redactedURLPreview: "https://tracker.example.org/rss.php?passkey=***",
      rules: [rule]
    )
    #expect(
      appState.saveRSSFeed(feed, rawURL: "https://tracker.example.org/rss.php?passkey=secret"))

    // Baseline poll.
    let baseline = try #require(await appState.pollRSSFeed(id: feed.id))
    #expect(baseline.matchedCount == 0)

    box.isSecondBatch = true
    let pollTask = Task { @MainActor in
      await appState.pollRSSFeed(id: feed.id)
    }

    // Wait until torrent metadata download starts, then rename the rule in flight.
    for await _ in renameStarted.stream { break }
    var renamedFeed = try #require(appState.rssFeeds.first(where: { $0.id == feed.id }))
    renamedFeed.rules[0].name = "Regex 4K Renamed"
    #expect(appState.saveRSSFeed(renamedFeed, rawURL: nil))

    allowDownloadFinish.continuation.yield()
    allowDownloadFinish.continuation.finish()

    let pollResult = try #require(await pollTask.value)
    #expect(pollResult.matchedCount == 1)
    #expect(pollResult.addedCount == 1)
  }

  @MainActor
  @Test("fetchCandidateFilesForCollisionCheck offloads selection and respects cancellation")
  func fetchCandidateFilesOffloadsAndCancels() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i269-collision-fetch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let rpcTransport = Issue269MockRPCTransport { request in
      let url = request.url ?? URL(fileURLWithPath: "/")
      let body =
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        ?? [:]
      let method = body["method"] as? String ?? ""
      switch method {
      case "session-get":
        return (Self.makeSessionJSON(), Self.makeHTTPResponse(url: url))
      case "torrent-get":
        let args = body["arguments"] as? [String: Any]
        let fields = args?["fields"] as? [String] ?? []
        if fields.contains("files") {
          let payload = """
            {"result":"success","arguments":{"torrents":[
              {"id":1,"hashString":"target-1","files":[
                {"name":"Target/a.mkv","length":100,"bytesCompleted":100}
              ]},
              {"id":2,"hashString":"sib-1","files":[
                {"name":"Target/a.mkv","length":100,"bytesCompleted":100}
              ]}
            ]}}
            """
          return (Data(payload.utf8), Self.makeHTTPResponse(url: url))
        }
        let listPayload = """
          {"result":"success","arguments":{"torrents":[
            {"id":1,"hashString":"target-1","name":"Target","status":6,"percentDone":1,
             "totalSize":100,"leftUntilDone":0,"rateDownload":0,"rateUpload":0,
             "uploadRatio":1,"uploadedEver":100,"downloadedEver":100,"eta":-1,
             "error":0,"errorString":"","downloadDir":"/downloads","addedDate":0},
            {"id":2,"hashString":"sib-1","name":"Sibling","status":6,"percentDone":1,
             "totalSize":100,"leftUntilDone":0,"rateDownload":0,"rateUpload":0,
             "uploadRatio":1,"uploadedEver":100,"downloadedEver":100,"eta":-1,
             "error":0,"errorString":"","downloadDir":"/downloads/Target","addedDate":0}
          ]}}
          """
        return (Data(listPayload.utf8), Self.makeHTTPResponse(url: url))
      default:
        return (
          Data(#"{"result":"success","arguments":{"torrents":[]}}"#.utf8),
          Self.makeHTTPResponse(url: url)
        )
      }
    }

    let appState = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: Issue269NoopNotifier()
    )
    await appState.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    let target = try #require(appState.torrents.first { $0.id == TorrentID("target-1") })
    let result = await appState.fetchCandidateFilesForCollisionCheck(targets: [target])
    #expect(result.status == .succeeded)
    #expect(result.requestedCandidateCount == 2)
    #expect(result.filesByTorrentID.count == 2)

    let cancelledTask = Task { @MainActor in
      withUnsafeCurrentTask { task in task?.cancel() }
      return await appState.fetchCandidateFilesForCollisionCheck(targets: [target])
    }
    let cancelledResult = await cancelledTask.value
    #expect(cancelledResult.status == .staleEpoch)
  }

  @MainActor
  @Test("prepareReclaimRemovalRequest offloads selection and rejects cancelled tasks")
  func prepareReclaimRemovalRequestOffloadsAndCancels() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "i269-reclaim-prepare")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let profile = ServerProfile.defaultLocal
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      userDefaults: defaults,
      autoStartPolling: false,
      nowProvider: { now }
    )
    let hash = String(repeating: "a", count: 40)
    let target = Torrent(
      id: TorrentID("h:\(hash)"),
      name: "ReclaimPack",
      status: .seed,
      percentDone: 1.0,
      totalSize: 10_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 2.0,
      uploadedEver: 20_000_000_000,
      downloadedEver: 10_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: now.addingTimeInterval(-200 * 86_400).timeIntervalSince1970,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.org/announce",
          host: "tracker.example.org",
          tier: 0,
          seederCount: 10
        )
      ],
      hashString: hash,
      isPrivate: false,
      isPrivateUnknown: false,
      sizeWhenDone: 10_000_000_000,
      secondsSeeding: 86_400,
      doneDate: now.addingTimeInterval(-100 * 86_400).timeIntervalSince1970,
      activityDate: now.addingTimeInterval(-60 * 86_400).timeIntervalSince1970
    )
    state.applyDeltaTorrentsForTesting([target], changedTorrents: [target], removedIDs: [])
    let report = try #require(await state.loadReclaimReport())
    #expect(report.candidates.map(\.id) == [target.id])

    let request = try #require(
      await state.prepareReclaimRemovalRequest(for: [target.id], in: report)
    )
    let syncRequest = try #require(state.makeReclaimRemovalRequest(for: [target.id], in: report))
    #expect(request.torrentIDs == syncRequest.torrentIDs)
    #expect(request.defaultDeleteLocalData == syncRequest.defaultDeleteLocalData)
    #expect(request.reclaimConnectionEpoch == syncRequest.reclaimConnectionEpoch)
    #expect(request.torrentIDs == [target.id])
    #expect(request.defaultDeleteLocalData)

    let cancelledTask = Task { @MainActor in
      withUnsafeCurrentTask { task in task?.cancel() }
      return await state.prepareReclaimRemovalRequest(for: [target.id], in: report)
    }
    #expect(await cancelledTask.value == nil)
  }
}
