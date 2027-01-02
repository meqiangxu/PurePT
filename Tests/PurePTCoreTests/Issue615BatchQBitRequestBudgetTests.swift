import Foundation
import Testing

@testable import PurePTCore

private struct Issue615RecordedRequest: Sendable {
  let path: String
  let query: String?
  let method: String
  let sequence: Int
}

private final class Issue615CountingTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var nextSequence = 0
  private var recorded: [Issue615RecordedRequest] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  var requests: [Issue615RecordedRequest] {
    lock.withLock { recorded }
  }

  func count(endingWith suffix: String) -> Int {
    lock.withLock {
      recorded.filter { $0.path.hasSuffix(suffix) }.count
    }
  }

  func firstSequence(endingWith suffix: String) -> Int? {
    lock.withLock {
      recorded.first { $0.path.hasSuffix(suffix) }?.sequence
    }
  }

  func requestsBefore(sequence: Int) -> [Issue615RecordedRequest] {
    lock.withLock {
      recorded.filter { $0.sequence < sequence }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    _ = lock.withLock { () -> Int in
      let current = nextSequence
      nextSequence += 1
      recorded.append(
        Issue615RecordedRequest(
          path: request.url?.path ?? "",
          query: request.url?.query,
          method: request.httpMethod ?? "GET",
          sequence: current
        )
      )
      return current
    }
    return try await handler(request)
  }
}

@Suite("Issue #615 qBittorrent batch request budget")
struct Issue615BatchQBitRequestBudgetTests {
  private static func makeProfile() -> ServerProfile {
    ServerProfile(
      name: "Issue 615 QBit",
      host: "127.0.0.1",
      port: 8080,
      rpcPath: "/api/v2",
      useHTTPS: false,
      username: "",
      password: "",
      engine: .qbittorrent
    )
  }

  private static func makeHash(_ index: Int) -> String {
    String(format: "%040x", index + 1)
  }

  private static func makeTorrentID(_ hash: String) throws -> TorrentID {
    try #require(TorrentID(validating: hash))
  }

  private static func makeHTTPResponse(
    url: URL,
    statusCode: Int = 200,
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

  private static func makePatchJSONObject(
    hash: String,
    name: String,
    state: String,
    progress: Double = 0.5,
    amountLeft: Int64 = 1024,
    size: Int64 = 2048,
    totalSize: Int64 = 2048,
    ratio: Double = 0.0,
    seedingTime: Int64 = 0,
    tracker: String = "",
    tags: String = "batch"
  ) throws -> Data {
    let dict: [String: Any] = [
      "hash": hash,
      "name": name,
      "state": state,
      "progress": progress,
      "amount_left": amountLeft,
      "size": size,
      "total_size": totalSize,
      "ratio": ratio,
      "seeding_time": seedingTime,
      "tracker": tracker,
      "tags": tags,
      "dlspeed": 0,
      "upspeed": 0,
      "uploaded": 0,
      "downloaded": 0,
      "eta": -1,
      "save_path": "/downloads",
      "added_on": 1_700_000_000,
      "completion_on": 0,
      "last_activity": 0,
      "num_seeds": 0,
      "num_leechs": 0,
      "priority": 0,
      "dl_limit": 0,
      "up_limit": 0,
      "ratio_limit": -2,
      "seeding_time_limit": -2,
      "inactive_seeding_time_limit": -2,
      "category": "",
      "auto_tmm": false,
      "time_active": 100,
    ]
    return try JSONSerialization.data(withJSONObject: dict)
  }

  private static func parseHashesQuery(from url: URL) -> [String] {
    guard
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let hashesValue = components.queryItems?.first(where: { $0.name == "hashes" })?.value
    else {
      return []
    }
    return hashesValue.split(separator: "|").map(String.init)
  }

  private static func joinJSONArray(_ items: [Data]) -> Data {
    var result = Data("[".utf8)
    for (idx, item) in items.enumerated() {
      if idx > 0 {
        result.append(contentsOf: [UInt8(ascii: ",")])
      }
      result.append(item)
    }
    result.append(contentsOf: [UInt8(ascii: "]")])
    return result
  }

  private static func makeTransport(
    patchesByHash: [String: Data],
    preferencesJSON: Data? = nil,
    trackersJSONByHash: [String: Data] = [:],
    propertiesJSONByHash: [String: Data] = [:],
    overrideInfoHandler: (@Sendable (URL) throws -> Data)? = nil
  ) -> Issue615CountingTransport {
    let defaultPrefs =
      preferencesJSON
      ?? Data(
        #"{"dht":false,"pex":false,"lsd":false,"max_connec":100}"#.utf8
      )
    let defaultProps = Data(
      #"{"save_path":"/downloads","piece_size":16384,"pieces_num":1,"is_private":true}"#.utf8
    )
    let emptyArray = Data("[]".utf8)
    return Issue615CountingTransport { request in
      let url = try #require(request.url)
      let path = url.path

      if path.hasSuffix("/app/webapiVersion") {
        return (
          Data("2.9.3".utf8),
          try Self.makeHTTPResponse(url: url, contentType: "text/plain")
        )
      }
      if path.hasSuffix("/app/preferences") {
        return (defaultPrefs, try Self.makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/transfer/speedLimitsMode") {
        return (
          Data("0".utf8),
          try Self.makeHTTPResponse(url: url, contentType: "text/plain")
        )
      }
      if path.hasSuffix("/torrents/info") {
        if let overrideInfoHandler {
          let data = try overrideInfoHandler(url)
          return (data, try Self.makeHTTPResponse(url: url))
        }
        let requested = Self.parseHashesQuery(from: url)
        let list: [Data]
        if requested.isEmpty {
          list = Array(patchesByHash.values)
        } else {
          list = requested.compactMap { patchesByHash[$0] }
        }
        return (Self.joinJSONArray(list), try Self.makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/torrents/trackers") {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let hash = components?.queryItems?.first(where: { $0.name == "hash" })?.value ?? ""
        let data = trackersJSONByHash[hash] ?? emptyArray
        return (data, try Self.makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/torrents/properties") {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let hash = components?.queryItems?.first(where: { $0.name == "hash" })?.value ?? ""
        let data = propertiesJSONByHash[hash] ?? defaultProps
        return (data, try Self.makeHTTPResponse(url: url))
      }
      if path.hasSuffix("/torrents/start")
        || path.hasSuffix("/torrents/resume")
        || path.hasSuffix("/torrents/stop")
        || path.hasSuffix("/torrents/pause")
        || path.hasSuffix("/torrents/recheck")
        || path.hasSuffix("/torrents/reannounce")
      {
        return (
          Data("Ok.".utf8),
          try Self.makeHTTPResponse(url: url, contentType: "text/plain")
        )
      }
      return (Data(), try Self.makeHTTPResponse(url: url, statusCode: 404))
    }
  }

  private static func makeTargets(
    profile: ServerProfile,
    hashes: [String],
    observedStatus: TorrentStatus
  ) throws -> [FleetBatchTarget] {
    try hashes.enumerated().map { idx, hash in
      let id = try Self.makeTorrentID(hash)
      return FleetBatchTarget(
        rowID: FleetRowID(serverID: profile.id, connectionGeneration: 1, torrentID: id),
        serverID: profile.id,
        connectionToken: profile.fleetConnectionToken,
        connectionGeneration: 1,
        torrentID: id,
        fallbackExpectedName: nil,
        displayName: "Torrent \(idx)",
        observedStatus: observedStatus,
        observedHitAndRunState: .notApplicable,
        observedAvailability: .live
      )
    }
  }

  private static func makeDependencies(
    profile: ServerProfile,
    backend: QBittorrentBackend,
    logStore: InMemoryBatchOperationLogStore = InMemoryBatchOperationLogStore(),
    rateLimiter: ReannounceRateLimiter = ReannounceRateLimiter(cooldownSeconds: 0)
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
      rateLimiter: rateLimiter,
      nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) }
    )
  }

  @Test("Resume batch of 250 qBittorrent rows skips inspector fan-out and dispatches promptly")
  func resumeBatchUsesBatchedInfoOnly() async throws {
    let profile = Self.makeProfile()
    let hashes = (0..<250).map { Self.makeHash($0) }
    var patches: [String: Data] = [:]
    for (idx, hash) in hashes.enumerated() {
      patches[hash] = try Self.makePatchJSONObject(
        hash: hash,
        name: "Stopped \(idx)",
        state: "pausedDL"
      )
    }
    let transport = Self.makeTransport(patchesByHash: patches)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: hashes, observedStatus: .stopped)
    let preview = FleetBatchExecutor.buildPreview(
      action: .resume,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )

    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )
    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 250)
    #expect(transport.count(endingWith: "/torrents/trackers") == 0)
    #expect(transport.count(endingWith: "/torrents/properties") == 0)
    // Initial pass: ceil(250/100) = 3; subsequent chunks (1..4): 4 * 1 = 4; total = 7.
    #expect(transport.count(endingWith: "/torrents/info") == 7)
    let firstStart = try #require(
      transport.firstSequence(endingWith: "/torrents/start")
        ?? transport.firstSequence(endingWith: "/torrents/resume")
    )
    let beforeFirstDispatch = transport.requestsBefore(sequence: firstStart)
    let infoBeforeFirst = beforeFirstDispatch.filter { $0.path.hasSuffix("/torrents/info") }.count
    let trackersBeforeFirst = beforeFirstDispatch.filter {
      $0.path.hasSuffix("/torrents/trackers")
    }.count
    let propsBeforeFirst = beforeFirstDispatch.filter {
      $0.path.hasSuffix("/torrents/properties")
    }.count
    #expect(infoBeforeFirst == 3)
    #expect(trackersBeforeFirst == 0)
    #expect(propsBeforeFirst == 0)
  }

  @Test("Verify batch uses batched torrents/info without inspector requests")
  func verifyBatchUsesBatchedInfoOnly() async throws {
    let profile = Self.makeProfile()
    let hashes = (0..<120).map { Self.makeHash($0) }
    var patches: [String: Data] = [:]
    for (idx, hash) in hashes.enumerated() {
      patches[hash] = try Self.makePatchJSONObject(
        hash: hash,
        name: "Seed \(idx)",
        state: "uploading",
        progress: 1.0,
        amountLeft: 0
      )
    }
    let transport = Self.makeTransport(patchesByHash: patches)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: hashes, observedStatus: .seed)
    let preview = FleetBatchExecutor.buildPreview(
      action: .verify,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 120)
    #expect(transport.count(endingWith: "/torrents/trackers") == 0)
    #expect(transport.count(endingWith: "/torrents/properties") == 0)
    // Initial pass: ceil(120/100) = 2; subsequent chunks (1..2): 2; total = 4.
    #expect(transport.count(endingWith: "/torrents/info") == 4)
  }

  @Test("Reannounce batch uses batched torrents/info without inspector requests")
  func reannounceBatchUsesBatchedInfoOnly() async throws {
    let profile = Self.makeProfile()
    let hashes = (0..<120).map { Self.makeHash($0) }
    var patches: [String: Data] = [:]
    for (idx, hash) in hashes.enumerated() {
      patches[hash] = try Self.makePatchJSONObject(
        hash: hash,
        name: "Seed \(idx)",
        state: "uploading",
        progress: 1.0,
        amountLeft: 0
      )
    }
    let transport = Self.makeTransport(patchesByHash: patches)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: hashes, observedStatus: .seed)
    let preview = FleetBatchExecutor.buildPreview(
      action: .reannounce,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 120)
    #expect(transport.count(endingWith: "/torrents/trackers") == 0)
    #expect(transport.count(endingWith: "/torrents/properties") == 0)
    #expect(transport.count(endingWith: "/torrents/info") == 4)
  }

  @Test("Pause with H&R disabled skips inspector fan-out")
  func pauseWithHRDisabledUsesBatchedInfoOnly() async throws {
    let profile = Self.makeProfile()
    let hashes = (0..<60).map { Self.makeHash($0) }
    var patches: [String: Data] = [:]
    for (idx, hash) in hashes.enumerated() {
      patches[hash] = try Self.makePatchJSONObject(
        hash: hash,
        name: "Seed \(idx)",
        state: "uploading",
        progress: 1.0,
        amountLeft: 0
      )
    }
    let transport = Self.makeTransport(patchesByHash: patches)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: hashes, observedStatus: .seed)
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 60)
    #expect(transport.count(endingWith: "/torrents/trackers") == 0)
    #expect(transport.count(endingWith: "/torrents/properties") == 0)
  }

  @Test("Pause with H&R tracker overrides retains full inspector evidence and protects rows")
  func pauseWithHRTrackerOverridesFetchesFullEvidence() async throws {
    let profile = Self.makeProfile()
    let hash = Self.makeHash(0)
    let patches = [
      hash: try Self.makePatchJSONObject(
        hash: hash,
        name: "Protected Seed",
        state: "uploading",
        progress: 1.0,
        amountLeft: 0,
        ratio: 0.2,
        seedingTime: 600,
        tracker: "https://tracker.protected.example/announce"
      )
    ]
    let trackerJSON = Data(
      """
      [{"url":"https://tracker.protected.example/announce",\
      "status":2,"tier":0,"num_peers":10,"num_seeds":5,"num_leeches":2,"msg":""}]
      """.utf8
    )
    let transport = Self.makeTransport(
      patchesByHash: patches,
      trackersJSONByHash: [hash: trackerJSON]
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: [hash], observedStatus: .seed)
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    let overrideRule = TrackerHitAndRunOverride(
      trackerHost: "tracker.protected.example",
      rule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0)
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 24, targetRatio: 1.0),
      privateTorrentsOnly: true,
      trackerOverrides: [overrideRule]
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: policy
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 0)
    #expect(result.totalCounts.skipped == 1)
    #expect(transport.count(endingWith: "/torrents/trackers") >= 1)
    #expect(transport.count(endingWith: "/torrents/properties") >= 1)
  }

  @Test("Pause with H&R privateTorrentsOnly retains properties check for privacy status")
  func pauseWithHRPrivateOnlyFetchesInspectorProperties() async throws {
    let profile = Self.makeProfile()
    let hash = Self.makeHash(0)
    let patches = [
      hash: try Self.makePatchJSONObject(
        hash: hash,
        name: "Public Torrent",
        state: "uploading",
        progress: 1.0,
        amountLeft: 0,
        ratio: 0.1,
        seedingTime: 60
      )
    ]
    let publicProps = Data(
      #"{"save_path":"/downloads","piece_size":16384,"pieces_num":1,"is_private":false}"#.utf8
    )
    let transport = Self.makeTransport(
      patchesByHash: patches,
      propertiesJSONByHash: [hash: publicProps]
    )
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let targets = try Self.makeTargets(profile: profile, hashes: [hash], observedStatus: .seed)
    let preview = FleetBatchExecutor.buildPreview(
      action: .pause,
      targets: targets,
      servers: [
        profile.id: FleetBatchServerPreviewContext(
          profile: profile,
          connectionGeneration: 1,
          availability: .live
        )
      ]
    )
    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(minimumSeedHours: 72, targetRatio: 1.0),
      privateTorrentsOnly: true,
      trackerOverrides: []
    )
    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: policy
    )

    let result = await FleetBatchExecutor.execute(
      preview: preview,
      config: config,
      dependencies: Self.makeDependencies(profile: profile, backend: backend)
    )

    #expect(result.totalCounts.confirmed == 1)
    #expect(transport.count(endingWith: "/torrents/properties") >= 1)
  }

  @Test("fetchFreshTorrentsInfo rejects duplicate and empty hashes")
  func fetchFreshTorrentsInfoValidatesHashes() async throws {
    let profile = Self.makeProfile()
    let hash = Self.makeHash(0)
    let id = try Self.makeTorrentID(hash)
    let dupA = try Self.makePatchJSONObject(hash: hash, name: "A", state: "pausedDL")
    let dupB = try Self.makePatchJSONObject(hash: hash, name: "B", state: "pausedDL")
    let duplicatePayload = Self.joinJSONArray([dupA, dupB])
    let dupTransport = Self.makeTransport(
      patchesByHash: [:],
      overrideInfoHandler: { _ in duplicatePayload }
    )
    let dupBackend = QBittorrentBackend(profile: profile, transport: dupTransport)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await dupBackend.fetchFreshTorrentsInfo(ids: [id])
    }

    let emptyItem = try Self.makePatchJSONObject(hash: "", name: "Empty", state: "pausedDL")
    let emptyPayload = Self.joinJSONArray([emptyItem])
    let emptyTransport = Self.makeTransport(
      patchesByHash: [:],
      overrideInfoHandler: { _ in emptyPayload }
    )
    let emptyBackend = QBittorrentBackend(profile: profile, transport: emptyTransport)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await emptyBackend.fetchFreshTorrentsInfo(ids: [id])
    }
  }

  @Test("reconcileAndPrepareRetry uses batched torrents/info without inspector fan-out")
  func reconcileUsesBatchedInfoOnly() async throws {
    let profile = Self.makeProfile()
    let hash = Self.makeHash(0)
    let id = try Self.makeTorrentID(hash)
    let patches = [
      hash: try Self.makePatchJSONObject(
        hash: hash,
        name: "Stopped Item",
        state: "pausedDL"
      )
    ]
    let transport = Self.makeTransport(patchesByHash: patches)
    let backend = QBittorrentBackend(profile: profile, transport: transport)
    let logStore = InMemoryBatchOperationLogStore()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let record = BatchOperationRecord(
      createdAt: now.addingTimeInterval(-30),
      updatedAt: now.addingTimeInterval(-30),
      serverID: profile.id,
      serverEngine: .qbittorrent,
      serverConnectionToken: profile.fleetConnectionToken,
      kind: .resume,
      items: [
        BatchOperationItem(
          torrentID: id,
          status: .unknown,
          failureCategory: .timeout,
          updatedAt: now.addingTimeInterval(-30)
        )
      ]
    )
    try logStore.recordIntent(record, now: now.addingTimeInterval(-30))

    let config = FleetBatchExecutionConfig(
      maxChunkSizePerRequest: 50,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false)
    )
    let prepared = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: [record],
      dependencies: Self.makeDependencies(profile: profile, backend: backend, logStore: logStore),
      config: config
    )

    if case .ready(let retryPreview) = prepared {
      #expect(retryPreview.totalSelectedCount == 1)
    } else {
      Issue.record("Expected ready retry preview, got \(prepared)")
    }
    #expect(transport.count(endingWith: "/torrents/info") == 1)
    #expect(transport.count(endingWith: "/torrents/trackers") == 0)
    #expect(transport.count(endingWith: "/torrents/properties") == 0)
  }

  @Test("fetchFreshTorrentsInfo observes share_limit_action only for validated payloads")
  func fetchFreshTorrentsInfoObservesShareLimitsSafely() async throws {
    let profile = Self.makeProfile()
    let hash = Self.makeHash(0)
    let id = try Self.makeTorrentID(hash)

    // Invalid duplicate payload must NOT set hasReportedShareLimitAction or mutate cache.
    let dupDictA = try Self.makePatchJSONObject(hash: hash, name: "A", state: "uploading")
    let dupDictB = try Self.makePatchJSONObject(hash: hash, name: "B", state: "uploading")
    let dupWithAction = try JSONSerialization.data(withJSONObject: [
      try #require(JSONSerialization.jsonObject(with: dupDictA) as? [String: Any])
        .merging(["share_limit_action": "Remove"], uniquingKeysWith: { _, new in new }),
      try #require(JSONSerialization.jsonObject(with: dupDictB) as? [String: Any])
        .merging(["share_limit_action": "Remove"], uniquingKeysWith: { _, new in new }),
    ])
    let dupTransport = Self.makeTransport(
      patchesByHash: [:],
      overrideInfoHandler: { _ in dupWithAction }
    )
    let dupBackend = QBittorrentBackend(profile: profile, transport: dupTransport)
    await #expect(throws: TransmissionRPCError.self) {
      _ = try await dupBackend.fetchFreshTorrentsInfo(ids: [id])
    }
    let dupReported = await dupBackend.hasReportedShareLimitActionForTest()
    #expect(!dupReported)

    // Valid payload updates hasReportedShareLimitAction and aborts conflicting pending write.
    let baseObj = try #require(
      JSONSerialization.jsonObject(
        with: try Self.makePatchJSONObject(hash: hash, name: "Seed", state: "uploading")
      ) as? [String: Any]
    )
    let stopData = try JSONSerialization.data(
      withJSONObject: [
        baseObj.merging(["share_limit_action": "Stop"], uniquingKeysWith: { _, new in new })
      ]
    )
    let removeData = try JSONSerialization.data(
      withJSONObject: [
        baseObj.merging(["share_limit_action": "Remove"], uniquingKeysWith: { _, new in new })
      ]
    )
    let stopTransport = Self.makeTransport(
      patchesByHash: [:],
      overrideInfoHandler: { _ in stopData }
    )
    let stopBackend = QBittorrentBackend(profile: profile, transport: stopTransport)
    let opID = UUID()
    await stopBackend.seedPendingShareLimit(hash: hash, operation: opID)
    _ = try await stopBackend.fetchFreshTorrentsInfo(ids: [id])
    let reported = await stopBackend.hasReportedShareLimitActionForTest()
    #expect(reported)
    let afterStop = await stopBackend.pendingShareLimitID(for: hash)
    #expect(afterStop == opID)

    let removeTransport = Self.makeTransport(
      patchesByHash: [:],
      overrideInfoHandler: { _ in removeData }
    )
    let removeBackend = QBittorrentBackend(profile: profile, transport: removeTransport)
    await removeBackend.seedPendingShareLimit(hash: hash, operation: opID)
    try await removeBackend.observeShareLimitAction(hash: hash, action: "Stop")
    _ = try await removeBackend.fetchFreshTorrentsInfo(ids: [id])
    let afterConflict = await removeBackend.pendingShareLimitID(for: hash)
    #expect(afterConflict == nil)
  }
}

extension QBittorrentBackend {
  fileprivate func hasReportedShareLimitActionForTest() -> Bool {
    cache.hasReportedShareLimitAction
  }

  fileprivate func pendingShareLimitID(for hash: String) -> UUID? {
    cache.pendingShareLimits[hash]?.id
  }

  fileprivate func seedPendingShareLimit(hash: String, operation: UUID) {
    cache.pendingShareLimits[hash] = PendingShareLimitUpdate(id: operation)
  }

  fileprivate func observeShareLimitAction(hash: String, action: String) throws {
    let data = Data(#"{"hash":"\#(hash)","share_limit_action":"\#(action)"}"#.utf8)
    let patch = try JSONDecoder().decode(QBittorrentTorrentPatch.self, from: data)
    let snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: patch)
    observeShareLimits(snapshot)
  }
}
