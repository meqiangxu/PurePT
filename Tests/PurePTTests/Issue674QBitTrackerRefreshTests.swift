import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private final class Issue674QBitTransport: RPCTransport, @unchecked Sendable {
  struct TrackerReply: Sendable {
    let url: String
    let status: Int
    let message: String
  }

  private let lock = NSLock()
  private var trackersByHash: [String: [TrackerReply]]
  private var trackersCountByHash: [String: Int]
  private var trackerRequestCounts: [String: Int] = [:]
  private var deleteBodies: [String] = []
  private var onMainDataFullSync: (@Sendable () -> Void)?

  init(
    trackersByHash: [String: [TrackerReply]],
    trackersCountByHash: [String: Int]? = nil
  ) {
    self.trackersByHash = trackersByHash
    if let trackersCountByHash {
      self.trackersCountByHash = trackersCountByHash
    } else {
      self.trackersCountByHash = trackersByHash.mapValues(\.count)
    }
  }

  var deleteRequests: [String] {
    lock.withLock { deleteBodies }
  }

  func trackerRequestCount(for hash: String) -> Int {
    lock.withLock { trackerRequestCounts[hash, default: 0] }
  }

  func setTrackers(_ replies: [TrackerReply], for hash: String, reportedCount: Int? = nil) {
    lock.withLock {
      trackersByHash[hash] = replies
      if let reportedCount {
        trackersCountByHash[hash] = reportedCount
      }
    }
  }

  func setOnMainDataFullSync(_ hook: (@Sendable () -> Void)?) {
    lock.withLock { onMainDataFullSync = hook }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let bodyString = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""

    if path.hasSuffix("/auth/login") {
      return Self.makeResponse(
        url: url,
        status: 200,
        body: "Ok.",
        headers: ["Set-Cookie": "SID=issue674-sid; Path=/; HttpOnly"]
      )
    }
    if path.hasSuffix("/app/webapiVersion") {
      return Self.makeResponse(url: url, status: 200, body: "2.9.3")
    }
    if path.hasSuffix("/app/version") {
      return Self.makeResponse(url: url, status: 200, body: "v4.6.7")
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return Self.makeResponse(url: url, status: 200, body: "0")
    }
    if path.hasSuffix("/app/preferences") {
      let prefs: [String: Any] = [
        "dht": false,
        "pex": false,
        "lsd": false,
        "save_path": "/downloads",
      ]
      return try Self.makeJSONResponse(url: url, object: prefs)
    }
    if path.hasSuffix("/sync/maindata") {
      let rid = queryItems.first(where: { $0.name == "rid" })?.value ?? "0"
      if rid == "0" {
        let hook = lock.withLock { onMainDataFullSync }
        hook?()
      }
      let torrents = lock.withLock { self.makeTorrentsMapLocked() }
      let payload: [String: Any] = [
        "rid": rid == "0" ? 1 : 2,
        "full_update": true,
        "torrents": torrents,
        "server_state": [
          "dl_info_speed": 0,
          "up_info_speed": 0,
          "dl_info_data": 0,
          "up_info_data": 0,
          "free_space_on_disk": 100_000_000_000,
        ],
        "categories": [String: Any](),
      ]
      return try Self.makeJSONResponse(url: url, object: payload)
    }
    if path.hasSuffix("/torrents/info") {
      let hashesParam = queryItems.first(where: { $0.name == "hashes" })?.value ?? ""
      let requested =
        hashesParam.isEmpty
        ? Set(lock.withLock { trackersByHash.keys })
        : Set(hashesParam.split(separator: "|").map { TorrentID.normalize(String($0)) })
      let torrents = lock.withLock { self.makeTorrentsMapLocked() }
      let list = requested.sorted().compactMap { torrents[$0] }
      return try Self.makeJSONResponse(url: url, object: list)
    }
    if path.hasSuffix("/torrents/trackers") {
      let hash = TorrentID.normalize(
        queryItems.first(where: { $0.name == "hash" })?.value ?? ""
      )
      let replies = lock.withLock { () -> [TrackerReply] in
        trackerRequestCounts[hash, default: 0] += 1
        return trackersByHash[hash] ?? []
      }
      let payload: [[String: Any]] = replies.enumerated().map { idx, reply in
        [
          "url": reply.url,
          "status": reply.status,
          "tier": idx,
          "num_peers": 0,
          "num_seeds": 0,
          "num_leeches": 0,
          "num_downloaded": 0,
          "msg": reply.message,
        ]
      }
      return try Self.makeJSONResponse(url: url, object: payload)
    }
    if path.hasSuffix("/torrents/properties") {
      let props: [String: Any] = [
        "save_path": "/downloads",
        "creation_date": 1_700_000_000,
        "piece_size": 16_384,
        "total_size": 2_048,
        "is_private": true,
      ]
      return try Self.makeJSONResponse(url: url, object: props)
    }
    if path.hasSuffix("/torrents/files") {
      let files: [[String: Any]] = [
        [
          "index": 0,
          "name": "sample/file.bin",
          "size": 2_048,
          "progress": 1.0,
          "priority": 1,
          "is_seed": true,
        ]
      ]
      return try Self.makeJSONResponse(url: url, object: files)
    }
    if path.hasSuffix("/torrents/delete") {
      lock.withLock { deleteBodies.append(bodyString) }
      return Self.makeResponse(url: url, status: 200, body: "")
    }
    return try Self.makeJSONResponse(url: url, object: [String: Any]())
  }

  private func makeTorrentsMapLocked() -> [String: [String: Any]] {
    var result: [String: [String: Any]] = [:]
    for hash in trackersByHash.keys.sorted() {
      let count = trackersCountByHash[hash] ?? trackersByHash[hash]?.count ?? 0
      result[hash] = [
        "hash": hash,
        "name": "Release \(hash.suffix(4))",
        "state": "stalledUP",
        "progress": 1.0,
        "size": 2_048,
        "total_size": 2_048,
        "amount_left": 0,
        "completed": 2_048,
        "dlspeed": 0,
        "upspeed": 0,
        "ratio": 2.0,
        "uploaded": 4_096,
        "downloaded": 2_048,
        "eta": 8_640_000,
        "save_path": "/downloads",
        "added_on": 1_700_000_000,
        "completion_on": 1_700_000_100,
        "last_activity": 1_700_000_200,
        "seeding_time": 86_400 * 10,
        "tracker": "",
        "trackers_count": count,
        "isPrivate": true,
      ]
    }
    return result
  }

  private static func makeJSONResponse(
    url: URL,
    object: Any,
    status: Int = 200
  ) throws -> (Data, URLResponse) {
    let data = try JSONSerialization.data(withJSONObject: object)
    return (
      data,
      try #require(
        HTTPURLResponse(
          url: url,
          statusCode: status,
          httpVersion: nil,
          headerFields: ["Content-Type": "application/json"]
        )
      )
    )
  }

  private static func makeResponse(
    url: URL,
    status: Int,
    body: String,
    headers: [String: String]? = nil
  ) -> (Data, URLResponse) {
    let response = HTTPURLResponse(
      url: url,
      statusCode: status,
      httpVersion: nil,
      headerFields: headers
    )
    return (
      Data(body.utf8),
      response
        ?? URLResponse(
          url: url,
          mimeType: "text/plain",
          expectedContentLength: 0,
          textEncodingName: nil
        )
    )
  }
}

@Suite("Issue 674 qBittorrent Tracker Refresh Before Cleanup Removal")
@MainActor
struct Issue674QBitTrackerRefreshTests {
  private static let hashA = String(format: "%040x", 0x674A)
  private static let hashB = String(format: "%040x", 0x674B)
  private static let announceURL = "https://tracker.example.org/announce"

  private static func makeState(
    transport: Issue674QBitTransport,
    defaults: UserDefaults
  ) -> AppState {
    let profile = ServerProfile(
      name: "qBit Local",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/",
      username: "admin",
      password: "secret",
      engine: .qbittorrent
    )
    let state = AppState(
      profiles: [profile],
      selectedProfileID: profile.id,
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false
    )
    state.hitAndRunPolicy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: .defaultPTRule,
      privateTorrentsOnly: true
    )
    return state
  }

  @Test("Timeout replacing cached unregistered error within TTL prevents delete")
  func timeoutWithinTTLPreventsDelete() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue674-timeout")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue674QBitTransport(
      trackersByHash: [
        Self.hashA: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ]
      ]
    )
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    #expect(state.torrents.count == 1)
    let snapshot = state.refreshTrackerFailureGroups()
    #expect(snapshot.groups.count == 1)
    let group = try #require(snapshot.groups.first)

    let preview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(itemA.canRemoveTaskOnly)
    let initialProbeCount = transport.trackerRequestCount(for: Self.hashA)
    #expect(initialProbeCount >= 1)

    // Within 60s TTL, tracker response changes to a temporary timeout while main-data
    // fields (working tracker empty, trackers_count == 1) remain identical.
    transport.setTrackers(
      [.init(url: Self.announceURL, status: 4, message: "Connection timed out")],
      for: Self.hashA
    )

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      confirmedTaskIDs: [itemA.id]
    )

    #expect(transport.trackerRequestCount(for: Self.hashA) > initialProbeCount)
    #expect(transport.deleteRequests.isEmpty)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeA.skipReason == .recoveredBeforeConfirmation)
  }

  @Test("Passkey rejection replacing cached unregistered error within TTL prevents delete")
  func passkeyRejectionWithinTTLPreventsDelete() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue674-passkey")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue674QBitTransport(
      trackersByHash: [
        Self.hashA: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ]
      ]
    )
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let group = try #require(snapshot.groups.first)
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(itemA.canRemoveTaskOnly)

    transport.setTrackers(
      [.init(url: Self.announceURL, status: 4, message: "Invalid passkey")],
      for: Self.hashA
    )

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      confirmedTaskIDs: [itemA.id]
    )

    #expect(transport.deleteRequests.isEmpty)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeA.skipReason == .recoveredBeforeConfirmation)
  }

  @Test("Incomplete tracker response skips only the affected task")
  func incompleteTrackerResponseSkipsAffectedTask() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue674-incomplete")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue674QBitTransport(
      trackersByHash: [
        Self.hashA: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ],
        Self.hashB: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ],
      ]
    )
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let group = try #require(snapshot.groups.first)
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    let itemB = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashB) })
    #expect(itemA.canRemoveTaskOnly)
    #expect(itemB.canRemoveTaskOnly)

    // Before confirmation, A claims 2 trackers in torrents/info but returns only 1.
    let hashA = Self.hashA
    let announceURL = Self.announceURL
    transport.setOnMainDataFullSync {
      transport.setTrackers(
        [.init(url: announceURL, status: 4, message: "Unregistered torrent")],
        for: hashA,
        reportedCount: 2
      )
    }

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      confirmedTaskIDs: [itemA.id, itemB.id]
    )

    #expect(transport.deleteRequests.count == 1)
    let deleted = try #require(transport.deleteRequests.first)
    #expect(deleted.contains(Self.hashB))
    #expect(!deleted.contains(Self.hashA))

    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    let outcomeB = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashB) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeB.status == .confirmed)
  }

  @Test("Empty message failing tracker within TTL does not reuse stale unregistered error")
  func emptyMessageFailureWithinTTLPreventsDelete() async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(scope: "issue674-empty-msg")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue674QBitTransport(
      trackersByHash: [
        Self.hashA: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ]
      ]
    )
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let group = try #require(snapshot.groups.first)
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(itemA.canRemoveTaskOnly)

    transport.setTrackers(
      [.init(url: Self.announceURL, status: 4, message: "")],
      for: Self.hashA
    )

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      confirmedTaskIDs: [itemA.id]
    )

    #expect(transport.deleteRequests.isEmpty)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeA.skipReason == .recoveredBeforeConfirmation)
  }

  @Test(
    "Updating or disabled tracker within TTL does not reuse stale unregistered error",
    arguments: [3, 0]
  )
  func nonAnnouncedTrackerWithinTTLPreventsDelete(status: Int) async throws {
    let (defaults, suiteName) = try TestUserDefaults.makeIsolated(
      scope: "issue674-status-\(status)"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let transport = Issue674QBitTransport(
      trackersByHash: [
        Self.hashA: [
          .init(url: Self.announceURL, status: 4, message: "Unregistered torrent")
        ]
      ]
    )
    let state = Self.makeState(transport: transport, defaults: defaults)

    await state.refresh(forceSessionFetch: true, forceFullSync: true)
    let snapshot = state.refreshTrackerFailureGroups()
    let group = try #require(snapshot.groups.first)
    let preview = await state.prepareTrackerCleanupRemovalPreview(for: group)
    let itemA = try #require(preview.items.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(itemA.canRemoveTaskOnly)

    transport.setTrackers(
      [.init(url: Self.announceURL, status: status, message: "")],
      for: Self.hashA
    )

    let result = await state.executeTrackerCleanupTaskOnlyRemoval(
      preview: preview,
      confirmedTaskIDs: [itemA.id]
    )

    #expect(transport.deleteRequests.isEmpty)
    #expect(result.confirmedCount == 0)
    #expect(result.skippedCount == 1)
    let outcomeA = try #require(result.outcomes.first { $0.torrentID == TorrentID(Self.hashA) })
    #expect(outcomeA.status == .skipped)
    #expect(outcomeA.skipReason == .recoveredBeforeConfirmation)
  }
}
