import Foundation
import Testing

@testable import PurePTCore

private final class Issue612MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    if let path = request.url?.path {
      lock.withLock { paths.append(path) }
    }
    return try await handler(request)
  }

  func count(pathSuffix: String) -> Int {
    lock.withLock { paths.filter { $0.hasSuffix(pathSuffix) }.count }
  }
}

private func makeIssue612Profile(port: Int = 18080) -> ServerProfile {
  ServerProfile(
    name: "Issue 612 qBit",
    host: "127.0.0.1",
    port: port,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue612Hash(_ index: Int) -> String {
  String(format: "%040x", index)
}

private func makeIssue612JSON(
  url: URL,
  json: String,
  statusCode: Int = 200
) throws -> (Data, HTTPURLResponse) {
  let response = try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
  return (Data(json.utf8), response)
}

private func makeIssue612MainData(hash: String, state: String, name: String = "Release.A") -> String
{
  """
  {
    "rid": 1,
    "full_update": true,
    "torrents": {
      "\(hash)": {
        "hash": "\(hash)",
        "name": "\(name)",
        "state": "\(state)",
        "progress": 1.0,
        "size": 4096,
        "total_size": 4096,
        "amount_left": 0,
        "tracker": "https://tracker.example/announce",
        "trackers_count": 1
      }
    }
  }
  """
}

private func makeIssue612InfoArray(
  hash: String,
  state: String,
  name: String = "Release.A"
) -> String {
  """
  [
    {
      "hash": "\(hash)",
      "name": "\(name)",
      "state": "\(state)",
      "progress": 1.0,
      "size": 4096,
      "total_size": 4096,
      "amount_left": 0,
      "tracker": "https://tracker.example/announce",
      "trackers_count": 1
    }
  ]
  """
}

private func makeIssue612TrackersJSON() -> String {
  """
  [
    {"url": "https://tracker.example/announce", "status": 2, "num_seeds": 1, "num_peers": 1}
  ]
  """
}

private func makeIssue612Dependencies(
  profile: ServerProfile,
  backend: QBittorrentBackend,
  logStore: InMemoryBatchOperationLogStore
) -> FleetBatchDependencies {
  FleetBatchDependencies(
    resolveServer: { id in
      guard id == profile.id else { return nil }
      return FleetBatchResolvedServer(
        profile: profile,
        connectionGeneration: 1,
        isAvailable: true,
        backend: backend
      )
    },
    logStore: logStore,
    rateLimiter: ReannounceRateLimiter(cooldownSeconds: 60),
    nowProvider: { Date(timeIntervalSince1970: 1_700_000_100) }
  )
}

private func makeIssue612PauseRecord(
  profile: ServerProfile,
  torrentID: TorrentID
) -> BatchOperationRecord {
  BatchOperationRecord(
    serverID: profile.id,
    serverEngine: profile.engine,
    serverConnectionToken: profile.fleetConnectionToken,
    kind: .pause,
    items: [
      BatchOperationItem(torrentID: torrentID, status: .unknown, failureCategory: .timeout)
    ]
  )
}

@Suite("Issue 612: Bypass qBittorrent cache when reconciling Fleet retries")
struct Issue612QBittorrentRetryReconcileTests {
  @Test("Lost-reply pause bypasses warm running cache and confirms paused live state")
  func lostReplyPauseBypassesWarmCacheAndConfirms() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(1)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue612JSON(url: url, json: makeIssue612TrackersJSON())
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue612JSON(url: url, json: #"{"save_path":"/data","is_private":true}"#)
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(
          url: url,
          json: makeIssue612InfoArray(hash: hash, state: "stoppedUP")
        )
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let warm = try await backend.getTorrentDelta(target: .all)
    #expect(warm.torrents.first?.status == .seed)
    let infoBefore = transport.count(pathSuffix: "/torrents/info")

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(transport.count(pathSuffix: "/torrents/info") == infoBefore + 1)
    #expect(outcome == .nothingToRetry)
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .confirmed)
    #expect(persisted.items.first?.failureCategory == nil)
  }

  @Test("Live running state bypasses cache, persists failed, and returns retry target")
  func liveRunningStateReturnsRetryTarget() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(2)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url,
          json: makeIssue612MainData(hash: hash, state: "stoppedUP")
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue612JSON(url: url, json: makeIssue612TrackersJSON())
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue612JSON(url: url, json: #"{"save_path":"/data","is_private":true}"#)
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(
          url: url,
          json: makeIssue612InfoArray(hash: hash, state: "uploading")
        )
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let warm = try await backend.getTorrentDelta(target: .all)
    #expect(warm.torrents.first?.status == .stopped)
    let infoBefore = transport.count(pathSuffix: "/torrents/info")

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(transport.count(pathSuffix: "/torrents/info") == infoBefore + 1)
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .failed)
    guard case .ready(let preview) = outcome else {
      Issue.record("Expected ready retry preview, got \(outcome)")
      return
    }
    #expect(preview.totalSelectedCount == 1)
    #expect(preview.serverGroups.first?.items.first?.target.torrentID == torrentID)
    #expect(preview.serverGroups.first?.items.first?.target.observedStatus == .seed)
  }

  @Test("Failed live torrents/info read retains unknown and blocks retry")
  func failedLiveInfoReadBlocksRetry() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(3)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(url: url, json: "{}", statusCode: 500)
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)
    let infoBefore = transport.count(pathSuffix: "/torrents/info")

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(transport.count(pathSuffix: "/torrents/info") == infoBefore + 1)
    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .unknown)
  }

  @Test("Incomplete inspector sub-read retains unknown and blocks retry")
  func incompleteTrackersReadBlocksRetry() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(4)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(
          url: url,
          json: makeIssue612InfoArray(hash: hash, state: "stoppedUP")
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue612JSON(url: url, json: "{}", statusCode: 500)
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue612JSON(url: url, json: #"{"save_path":"/data","is_private":true}"#)
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .unknown)
  }

  @Test("Missing hash in live torrents/info does not fall back to warm cache")
  func missingHashDoesNotFallBackToCache() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(5)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(url: url, json: "[]")
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .unknown)
  }

  @Test("Duplicate torrents/info patches fail closed on forceRefresh without mutating cache")
  func duplicatePatchesFailClosedOnForceRefresh() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(6)
    let torrentID = try #require(TorrentID(validating: hash))

    let duplicateInfo = """
      [
        {"hash": "\(hash)", "name": "Release.A", "state": "stoppedUP", "progress": 1.0},
        {"hash": "\(hash)", "name": "Release.A", "state": "uploading", "progress": 1.0}
      ]
      """
    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(url: url, json: duplicateInfo)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue612JSON(url: url, json: makeIssue612TrackersJSON())
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue612JSON(url: url, json: #"{"save_path":"/data","is_private":true}"#)
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .unknown)

    // Verify warm cache was not overwritten by either duplicate patch.
    let cached = try await backend.getTorrents(ids: [torrentID])
    #expect(cached.first?.status == .seed)
  }

  @Test("Empty-hash patch in torrents/info fails closed on forceRefresh")
  func emptyHashPatchFailsClosedOnForceRefresh() async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(7)
    let torrentID = try #require(TorrentID(validating: hash))

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url, json: makeIssue612MainData(hash: hash, state: "uploading"))
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(url: url, json: #"[{"state":"stoppedUP","progress":1.0}]"#)
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    var threwDecodingError = false
    do {
      _ = try await backend.fetchInspectorTorrents(
        ids: [torrentID],
        includeFiles: false,
        includeFileStats: false,
        includePeers: false,
        includePieces: false,
        forceRefresh: true
      )
    } catch TransmissionRPCError.decodingError {
      threwDecodingError = true
    }
    #expect(threwDecodingError)

    // Cached snapshot remains untouched after rejected malformed response.
    let record = makeIssue612PauseRecord(profile: profile, torrentID: torrentID)
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )
    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
  }

  @Test(
    "Missing or unrecognized live state retains unknown and blocks retry",
    arguments: [
      (BatchOperationKind.pause, "missing"),
      (BatchOperationKind.pause, "mysteryFutureState"),
      (BatchOperationKind.resume, "missing"),
      (BatchOperationKind.resume, "mysteryFutureState"),
      (BatchOperationKind.verify, "missing"),
      (BatchOperationKind.verify, "mysteryFutureState"),
    ]
  )
  func missingOrUnrecognizedLiveStateRetainsUnknown(
    kind: BatchOperationKind,
    stateMode: String
  ) async throws {
    let profile = makeIssue612Profile()
    let hash = makeIssue612Hash(8)
    let torrentID = try #require(TorrentID(validating: hash))
    let stateField = stateMode == "missing" ? "" : #""state": "\#(stateMode)","#
    let liveInfoJSON = """
      [
        {
          "hash": "\(hash)",
          "name": "Release.A",
          \(stateField)
          "progress": 1.0,
          "size": 4096,
          "total_size": 4096,
          "amount_left": 0,
          "tracker": "https://tracker.example/announce",
          "trackers_count": 1
        }
      ]
      """
    let warmState = kind == .resume ? "stoppedUP" : "uploading"

    let transport = Issue612MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue612JSON(
          url: url,
          json: makeIssue612MainData(hash: hash, state: warmState)
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue612JSON(url: url, json: liveInfoJSON)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue612JSON(url: url, json: makeIssue612TrackersJSON())
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue612JSON(url: url, json: #"{"save_path":"/data","is_private":true}"#)
      }
      return try makeIssue612JSON(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: profile, transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let record = BatchOperationRecord(
      serverID: profile.id,
      serverEngine: profile.engine,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: kind,
      items: [
        BatchOperationItem(torrentID: torrentID, status: .unknown, failureCategory: .timeout)
      ]
    )
    let logStore = InMemoryBatchOperationLogStore(records: [record])
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: makeIssue612Dependencies(
        profile: profile, backend: backend, logStore: logStore
      ),
      config: FleetBatchExecutionConfig()
    )

    #expect(outcome == .blockedReconciliationRequired(unknownRecordIDs: [record.id]))
    let persisted = try #require(logStore.loadAll().first { $0.id == record.id })
    #expect(persisted.items.first?.status == .unknown)
    #expect(persisted.items.first?.failureCategory == .timeout)
    #expect(persisted.items.first?.reconciledAt == nil)
  }
}
