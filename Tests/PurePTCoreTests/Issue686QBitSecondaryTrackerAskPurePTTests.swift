import Foundation
import Testing

@testable import PurePTCore

private final class Issue686MockTransport: RPCTransport, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    try await handler(request)
  }
}

private final class Issue686RequestCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []

  func record(_ path: String) {
    lock.withLock {
      paths.append(path)
    }
  }

  func count(containing substring: String) -> Int {
    lock.withLock {
      paths.filter { $0.contains(substring) }.count
    }
  }
}

@Suite("Issue #686 qBittorrent Secondary Tracker Ask PurePT")
struct Issue686QBitSecondaryTrackerAskPurePTTests {
  private static let taskHash = "0123456789abcdef0123456789abcdef01234567"
  private static let primaryHost = "primary.tracker.example"
  private static let secondaryHost = "secondary.tracker.example"

  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      name: "QBit-Secondary",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      username: "",
      password: "",
      engine: .qbittorrent
    )
  }

  private static func makeHTTPResponse(for request: URLRequest) throws -> HTTPURLResponse {
    let url = try #require(request.url)
    return try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      )
    )
  }

  private static func makeTorrentsInfoJSON(now: Date, trackersCount: Int = 2) -> String {
    let doneOn = Int64(now.addingTimeInterval(-7200).timeIntervalSince1970)
    return """
      [
        {
          "hash": "\(taskHash)",
          "name": "Dual Tracker Release",
          "state": "stalledUP",
          "size": 1073741824,
          "total_size": 1073741824,
          "progress": 1.0,
          "amount_left": 0,
          "ratio": 1.5,
          "seeding_time": 7200,
          "completion_on": \(doneOn),
          "added_on": \(doneOn - 600),
          "last_activity": \(Int64(now.timeIntervalSince1970)),
          "save_path": "/downloads",
          "tracker": "https://\(primaryHost)/announce",
          "trackers_count": \(trackersCount)
        }
      ]
      """
  }

  private static func makeCompleteTrackersJSON() -> String {
    """
    [
      {
        "url": "https://\(primaryHost)/announce",
        "status": 2,
        "tier": 0,
        "num_peers": 10,
        "num_seeds": 8,
        "num_leeches": 2,
        "num_downloaded": 50,
        "msg": ""
      },
      {
        "url": "https://\(secondaryHost)/announce",
        "status": 4,
        "tier": 1,
        "num_peers": 0,
        "num_seeds": 0,
        "num_leeches": 0,
        "num_downloaded": 0,
        "msg": "Unregistered torrent"
      }
    ]
    """
  }

  private static func makeIncompleteTrackersJSON() -> String {
    """
    [
      {
        "url": "https://\(primaryHost)/announce",
        "status": 2,
        "tier": 0,
        "num_peers": 10,
        "num_seeds": 8,
        "num_leeches": 2,
        "num_downloaded": 50,
        "msg": ""
      }
    ]
    """
  }

  private static func makeService(
    scope: String,
    trackersJSON: String,
    now: Date,
    policy: HitAndRunPolicy = HitAndRunPolicy(isEnabled: false)
  ) throws -> (AskPurePTQueryService, Issue686RequestCounter, UserDefaults, String) {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: scope)
    let profile = makeProfile()
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)
    try store.saveHitAndRunPolicy(policy)

    let counter = Issue686RequestCounter()
    let infoJSON = makeTorrentsInfoJSON(now: now)
    let transport = Issue686MockTransport { request in
      let path = request.url?.path ?? ""
      counter.record(path)
      let response = try makeHTTPResponse(for: request)
      if path.contains("/auth/login") {
        return (Data("Ok.".utf8), response)
      }
      if path.contains("/app/webapiVersion") {
        return (Data("2.9.3".utf8), response)
      }
      if path.contains("/torrents/info") {
        return (Data(infoJSON.utf8), response)
      }
      if path.contains("/torrents/trackers") {
        return (Data(trackersJSON.utf8), response)
      }
      if path.contains("/sync/maindata") {
        let json = """
          {
            "rid": 1,
            "full_update": true,
            "torrents": {
              "\(taskHash)": {
                "hash": "\(taskHash)",
                "name": "Dual Tracker Release",
                "state": "stalledUP",
                "size": 1073741824,
                "total_size": 1073741824,
                "progress": 1.0,
                "amount_left": 0,
                "ratio": 1.5,
                "seeding_time": 7200,
                "save_path": "/downloads",
                "tracker": "https://\(primaryHost)/announce",
                "trackers_count": 2
              }
            }
          }
          """
        return (Data(json.utf8), response)
      }
      return (Data("{}".utf8), response)
    }

    let queryService = AskPurePTQueryService(
      store: store,
      backendFactory: { resolved in
        QBittorrentBackend(profile: resolved, transport: transport)
      },
      nowProvider: { now }
    )
    return (queryService, counter, defaults, suiteName)
  }

  @Test("Working primary and failed secondary match error, host, search, and diagnostics")
  func secondaryFailureMatchesTasksAndDiagnostics() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let (queryService, counter, defaults, suiteName) = try Self.makeService(
      scope: "issue686-secondary-failure",
      trackersJSON: Self.makeCompleteTrackersJSON(),
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let errorResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(hasError: true)
    )
    #expect(errorResult.matchedCount == 1)
    #expect(errorResult.payload.first?.torrentID == Self.taskHash)
    #expect(errorResult.payload.first?.hasError == true)
    #expect(errorResult.payload.first?.trackerHosts.contains(Self.primaryHost) == true)
    #expect(errorResult.payload.first?.trackerHosts.contains(Self.secondaryHost) == true)
    #expect(errorResult.serverFailures.isEmpty)

    let healthyResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(hasError: false)
    )
    #expect(healthyResult.matchedCount == 0)

    let trackerResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(tracker: Self.secondaryHost)
    )
    #expect(trackerResult.matchedCount == 1)
    #expect(trackerResult.payload.first?.torrentID == Self.taskHash)

    let searchResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(search: Self.secondaryHost)
    )
    #expect(searchResult.matchedCount == 1)
    #expect(searchResult.payload.first?.torrentID == Self.taskHash)

    let statusErrorResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "error")
    )
    #expect(statusErrorResult.matchedCount == 1)
    #expect(statusErrorResult.payload.first?.torrentID == Self.taskHash)
    #expect(statusErrorResult.payload.first?.hasError == true)
    #expect(statusErrorResult.payload.first?.trackerHosts.contains(Self.primaryHost) == true)
    #expect(statusErrorResult.payload.first?.trackerHosts.contains(Self.secondaryHost) == true)
    #expect(statusErrorResult.serverFailures.isEmpty)

    let diagnostics = try await queryService.getGroupedDiagnostics(scope: .active, locale: "en")
    #expect(diagnostics.availability == .live)
    #expect(diagnostics.matchedCount == 1)
    let sample = try #require(diagnostics.payload.first?.sampleTasks.first)
    #expect(sample.torrentID == Self.taskHash)
    #expect(sample.trackerHosts.contains(Self.primaryHost))
    #expect(sample.trackerHosts.contains(Self.secondaryHost))
    #expect(sample.redactedErrorMessage.contains("Unregistered"))

    #expect(counter.count(containing: "/torrents/trackers") >= 6)
  }

  @Test("Incomplete tracker probe fails closed for both task queries and diagnostics")
  func incompleteProbeFailsClosed() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let (queryService, _, defaults, suiteName) = try Self.makeService(
      scope: "issue686-incomplete-probe",
      trackersJSON: Self.makeIncompleteTrackersJSON(),
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let errorResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(hasError: true)
    )
    #expect(errorResult.matchedCount == 0)
    #expect(errorResult.availability != .live)
    #expect(errorResult.serverFailures.count == 1)

    let trackerResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(tracker: Self.secondaryHost)
    )
    #expect(trackerResult.matchedCount == 0)
    #expect(trackerResult.availability != .live)
    #expect(trackerResult.serverFailures.count == 1)

    let statusErrorResult = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter(status: "error")
    )
    #expect(statusErrorResult.matchedCount == 0)
    #expect(statusErrorResult.availability != .live)
    #expect(statusErrorResult.serverFailures.count == 1)

    let diagnostics = try await queryService.getGroupedDiagnostics(scope: .active, locale: "en")
    #expect(diagnostics.matchedCount == 0)
    #expect(diagnostics.availability != .live)
    #expect(diagnostics.serverFailures.count == 1)
  }

  @Test("Unfiltered task query without H&R overrides skips tracker probes")
  func unfilteredQuerySkipsTrackerProbes() async throws {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let (queryService, counter, defaults, suiteName) = try Self.makeService(
      scope: "issue686-unfiltered-skips-probe",
      trackersJSON: Self.makeCompleteTrackersJSON(),
      now: now
    )
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let result = try await queryService.queryTasks(
      scope: .active,
      filter: AskPurePTTaskFilter()
    )
    #expect(result.matchedCount == 1)
    #expect(counter.count(containing: "/torrents/trackers") == 0)
  }
}
