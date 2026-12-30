import Foundation
import Testing

@testable import PurePTCore

private func makeIssue256Profile(host: String = "127.0.0.1") -> ServerProfile {
  ServerProfile(
    name: "Issue 256 Test",
    host: host,
    port: 8080,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: "",
    password: "",
    engine: .qbittorrent
  )
}

private func makeIssue256Hash(index: Int) -> String {
  String(format: "%040x", index)
}

private func makeIssue256HTTPResponse(url: URL, statusCode: Int = 200) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
  )
}

private func makeIssue256JSONResponse(
  url: URL,
  json: String,
  statusCode: Int = 200
) throws -> (Data, HTTPURLResponse) {
  (Data(json.utf8), try makeIssue256HTTPResponse(url: url, statusCode: statusCode))
}

/// Deterministic single-shot request gate for coordinating async race tests without sleeps.
private final class RequestGate: @unchecked Sendable {
  private let lock = NSLock()
  private var entered = false
  private var opened = false
  private var enteredWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var gateWaiters: [CheckedContinuation<Void, Never>] = []

  func arrive() async {
    let shouldWait = lock.withLock { () -> Bool in
      entered = true
      let waiters = Array(enteredWaiters.values)
      enteredWaiters.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
      return !opened
    }
    guard shouldWait else { return }
    await withCheckedContinuation { continuation in
      let resumeNow = lock.withLock { () -> Bool in
        if opened { return true }
        gateWaiters.append(continuation)
        return false
      }
      if resumeNow {
        continuation.resume()
      }
    }
  }

  func waitUntilEntered(timeout: Duration = .seconds(60)) async throws {
    let waiterID = UUID()
    let alreadyEntered = lock.withLock { entered }
    if alreadyEntered { return }

    let timeoutTask = Task {
      try? await Task.sleep(for: timeout)
      let expired = self.lock.withLock { self.enteredWaiters.removeValue(forKey: waiterID) }
      expired?.resume(throwing: Issue256GateTimeoutError())
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let resumeNow = lock.withLock { () -> Bool in
          if entered { return true }
          enteredWaiters[waiterID] = continuation
          return false
        }
        if resumeNow {
          continuation.resume()
        }
      }
    } onCancel: {
      let cancelled = lock.withLock { enteredWaiters.removeValue(forKey: waiterID) }
      cancelled?.resume(throwing: CancellationError())
    }
  }

  func open() {
    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      opened = true
      let pending = gateWaiters
      gateWaiters.removeAll()
      return pending
    }
    for waiter in waiters {
      waiter.resume()
    }
  }
}

private struct Issue256GateTimeoutError: Error {}

private final class Issue256MockTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedPaths: [String] = []
  private var recordedQueries: [String] = []
  private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
    self.handler = handler
  }

  func count(pathSuffix: String, queryContains: String? = nil) -> Int {
    lock.withLock {
      zip(recordedPaths, recordedQueries).filter { path, query in
        guard path.hasSuffix(pathSuffix) else { return false }
        if let queryContains {
          return query.contains(queryContains)
        }
        return true
      }.count
    }
  }

  func fullInfoRequestCount() -> Int {
    lock.withLock {
      zip(recordedPaths, recordedQueries).filter { path, query in
        path.hasSuffix("/torrents/info") && !query.contains("hashes=")
      }.count
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    lock.withLock {
      recordedPaths.append(url.path)
      recordedQueries.append(url.query ?? "")
    }
    return try await handler(request)
  }
}

@Suite("Issue #256 qBittorrent size fallback and inspector cache consistency")
struct Issue256QBittorrentFixesTests {
  @Test("Explicit size 0 with total_size > 0 marks torrent all-files-unwanted and non-reclaimable")
  func explicitZeroSizeMapsToAllFilesUnwanted() throws {
    let hash = makeIssue256Hash(index: 1)
    func makeJSON(size: Int64) -> String {
      """
      {
        "hash": "\(hash)",
        "name": "Deselected Pack",
        "state": "uploading",
        "size": \(size),
        "total_size": 10000000000,
        "amount_left": 0,
        "progress": 1.0,
        "completion_on": 1700000000,
        "seeding_time": 864000,
        "ratio": 3.0,
        "num_complete": 10,
        "tracker": "https://tracker.example/announce"
      }
      """
    }
    let unwantedPatch = try JSONDecoder().decode(
      QBittorrentTorrentPatch.self,
      from: Data(makeJSON(size: 0).utf8)
    )
    let unwantedTorrent = QBittorrentTorrentSnapshot(hash: hash, patch: unwantedPatch).toTorrent()

    #expect(unwantedTorrent.totalSize == 10_000_000_000)
    #expect(unwantedTorrent.sizeWhenDone == 0)
    #expect(unwantedTorrent.hasAllFilesUnwanted)
    #expect(unwantedTorrent.displayedProgress == 0)
    #expect(unwantedTorrent.effectiveTotalBytes == 0)
    #expect(unwantedTorrent.completedBytes == 0)
    #expect(!unwantedTorrent.isCompleted)

    let selectedPatch = try JSONDecoder().decode(
      QBittorrentTorrentPatch.self,
      from: Data(makeJSON(size: 10_000_000_000).utf8)
    )
    let selectedTorrent = QBittorrentTorrentSnapshot(hash: hash, patch: selectedPatch).toTorrent()
    #expect(!selectedTorrent.hasAllFilesUnwanted)
    #expect(selectedTorrent.isCompleted)

    let policy = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 72,
        targetRatio: 1.0
      ),
      privateTorrentsOnly: false
    )
    #expect(policy.evaluate(for: unwantedTorrent).status == .pendingCompletion)
    #expect(policy.evaluate(for: selectedTorrent).status == .satisfied)

    let criteria = ReclaimCriteria(
      minInactiveDays: 0,
      minSizeBytes: 1,
      minSeeders: 0,
      includeUnknownSeederCount: true,
      minRatio: 0
    )
    let unwantedReport = SeedingReclaimer.evaluate(
      torrents: [unwantedTorrent],
      hitAndRunPolicy: policy,
      criteria: criteria
    )
    #expect(unwantedReport.candidates.isEmpty)
    #expect(unwantedReport.totalReclaimableBytes == 0)

    // Positive control: identical torrent with size == total_size is reclaimable.
    let selectedReport = SeedingReclaimer.evaluate(
      torrents: [selectedTorrent],
      hitAndRunPolicy: policy,
      criteria: criteria
    )
    #expect(selectedReport.candidates.count == 1)
    #expect(selectedReport.totalReclaimableBytes == 10_000_000_000)
  }

  @Test("Missing size field falls back to total_size and delta patches preserve explicit 0")
  func missingSizeFallsBackAndDeltaPreservesZero() throws {
    let hash = makeIssue256Hash(index: 2)
    let missingSizeJSON = """
      {
        "hash": "\(hash)",
        "name": "Completed Without Size Key",
        "state": "uploading",
        "total_size": 10000000000,
        "amount_left": 0,
        "progress": 1.0,
        "completion_on": 1700000000
      }
      """
    let missingPatch = try JSONDecoder().decode(
      QBittorrentTorrentPatch.self,
      from: Data(missingSizeJSON.utf8)
    )
    var snapshot = QBittorrentTorrentSnapshot(hash: hash, patch: missingPatch)
    let initialTorrent = snapshot.toTorrent()
    #expect(snapshot.size == nil)
    #expect(initialTorrent.totalSize == 10_000_000_000)
    #expect(initialTorrent.sizeWhenDone == 10_000_000_000)
    #expect(!initialTorrent.hasAllFilesUnwanted)
    #expect(initialTorrent.isCompleted)

    let deselectedDelta = try JSONDecoder().decode(
      QBittorrentTorrentPatch.self,
      from: Data(#"{"size": 0, "amount_left": 0, "progress": 1.0}"#.utf8)
    )
    snapshot.apply(deselectedDelta)
    let afterDeselect = snapshot.toTorrent()
    #expect(afterDeselect.sizeWhenDone == 0)
    #expect(afterDeselect.hasAllFilesUnwanted)
    #expect(!afterDeselect.isCompleted)

    let speedOnlyDelta = try JSONDecoder().decode(
      QBittorrentTorrentPatch.self,
      from: Data(#"{"upspeed": 512}"#.utf8)
    )
    snapshot.apply(speedOnlyDelta)
    #expect(snapshot.size == 0)
    #expect(snapshot.toTorrent().hasAllFilesUnwanted)
  }

  @Test("getSessionStats fetches full torrents/info after getTorrents(ids:) at lastRid == 0")
  func sessionStatsAfterInspectorFetchAtRidZero() async throws {
    let hashes = (1...5).map { makeIssue256Hash(index: $0) }
    let targetID = try #require(TorrentID(validating: hashes[0]))
    let fullListJSON =
      "["
      + hashes.map { hash in
        #"{"hash":"\#(hash)","name":"T","state":"uploading"}"#
      }.joined(separator: ",")
      + "]"
    let singleJSON = #"[{"hash":"\#(hashes[0])","name":"T0","state":"uploading"}]"#

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":10,"up_info_speed":20,"dl_info_data":1,"up_info_data":2}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        if url.query?.contains("hashes=") == true {
          return try makeIssue256JSONResponse(url: url, json: singleJSON)
        }
        return try makeIssue256JSONResponse(url: url, json: fullListJSON)
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: "{}")
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    let inspected = try await backend.getTorrents(
      ids: [targetID],
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    #expect(inspected.map(\.id) == [targetID])

    let stats = try await backend.getSessionStats()
    #expect(stats.torrentCount == 5)
    #expect(stats.activeTorrentCount == 5)
    #expect(stats.pausedTorrentCount == 0)
    #expect(transport.fullInfoRequestCount() == 1)
  }

  @Test("Full sync returning rid 0 still satisfies getSessionStats without refetching info")
  func sessionStatsUsesFullSyncEvenWhenServerReturnsRidZero() async throws {
    let hashes = (1...3).map { makeIssue256Hash(index: $0) }
    let torrentsMap = hashes.map { hash in
      #""\#(hash)":{"hash":"\#(hash)","name":"T","state":"uploading"}"#
    }.joined(separator: ",")

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"rid":0,"full_update":true,"torrents":{\#(torrentsMap)}}"#
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        Issue.record("Unexpected torrents/info request after completed full sync")
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)
    let stats = try await backend.getSessionStats()
    #expect(stats.torrentCount == 3)
    #expect(transport.fullInfoRequestCount() == 0)
  }

  @Test("clearSession during fetchInspectorTorrents throws profileChanged and avoids stale caches")
  func clearSessionDuringInspectorFetchPreventsStaleCaches() async throws {
    let hash = makeIssue256Hash(index: 10)
    let id = try #require(TorrentID(validating: hash))
    let filesGate = RequestGate()
    let filesJSON = #"[{"index":7,"name":"a.mkv","size":10,"progress":0,"priority":1}]"#

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"T","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/downloads"}"#)
      }
      if url.path.hasSuffix("/torrents/files") {
        await filesGate.arrive()
        return try makeIssue256JSONResponse(url: url, json: filesJSON)
      }
      if url.path.hasSuffix("/torrents/filePrio") {
        return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    let fetchTask = Task {
      try await backend.getTorrentDelta(target: .ids([id]), includeFiles: true)
    }
    defer { filesGate.open() }
    try await filesGate.waitUntilEntered()

    await backend.clearSession()
    filesGate.open()

    do {
      _ = try await fetchTask.value
      Issue.record("Expected profileChanged after clearSession during inspector fetch")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    // No stale file index cache should remain after clearSession().
    try await backend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: false)
    #expect(transport.count(pathSuffix: "/torrents/files") == 2)
  }

  @Test("updateProfile during fetchInspectorTorrents throws profileChanged and isolates caches")
  func updateProfileDuringInspectorFetchThrowsAndIsolatesCaches() async throws {
    let hash = makeIssue256Hash(index: 11)
    let id = try #require(TorrentID(validating: hash))
    let propsGate = RequestGate()

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"T","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        await propsGate.arrive()
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/old"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(
      profile: makeIssue256Profile(host: "127.0.0.1"),
      transport: transport
    )
    let fetchTask = Task {
      try await backend.getTorrentDelta(target: .ids([id]))
    }
    defer { propsGate.open() }
    try await propsGate.waitUntilEntered()

    await backend.updateProfile(makeIssue256Profile(host: "127.0.0.2"))
    propsGate.open()

    do {
      _ = try await fetchTask.value
      Issue.record("Expected profileChanged after updateProfile during inspector fetch")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }

    // Properties cache must not contain the stale response from the previous profile.
    _ = try await backend.getTorrentDelta(target: .ids([id]))
    #expect(transport.count(pathSuffix: "/torrents/properties") == 2)
  }

  @Test("removeTorrents during fetchInspectorTorrents prevents zombie torrent and stale caches")
  func removeDuringInspectorFetchPreventsResurrectionAndStaleCaches() async throws {
    let hashA = makeIssue256Hash(index: 20)
    let hashB = makeIssue256Hash(index: 21)
    let idA = try #require(TorrentID(validating: hashA))
    let filesGate = RequestGate()

    let fullMainData = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(hashA)": {"hash": "\(hashA)", "name": "A", "state": "uploading"},
          "\(hashB)": {"hash": "\(hashB)", "name": "B", "state": "uploading"}
        }
      }
      """

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(url: url, json: fullMainData)
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hashA)","name":"A","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/a"}"#)
      }
      if url.path.hasSuffix("/torrents/files") {
        await filesGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"index":9,"name":"stale.mkv","size":10,"progress":0,"priority":1}]"#
        )
      }
      if url.path.hasSuffix("/torrents/delete") || url.path.hasSuffix("/torrents/filePrio") {
        return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let inspectorTask = Task {
      try await backend.getTorrentDelta(target: .ids([idA]), includeFiles: true)
    }
    defer { filesGate.open() }
    try await filesGate.waitUntilEntered()

    try await backend.removeTorrents(ids: [idA], deleteLocalData: false)
    filesGate.open()

    let response = try await inspectorTask.value
    #expect(response.torrents.isEmpty)

    let stats = try await backend.getSessionStats()
    #expect(stats.torrentCount == 1)

    // Verify stale file indices from the pre-removal fetch were not cached.
    try await backend.setFilesWanted(torrentID: idA, fileIndices: [0], wanted: false)
    #expect(transport.count(pathSuffix: "/torrents/files") == 2)

    // Verify pre-removal properties were evicted and are refetched on a later inspection.
    _ = try await backend.getTorrentDelta(target: .ids([idA]))
    #expect(transport.count(pathSuffix: "/torrents/properties") == 2)
  }

  @Test(
    "sync/maindata removing missing inspector hash during torrents/info avoids zombie",
    arguments: [0, 1]
  )
  func syncRemovingMissingInspectorHashAvoidsZombie(serverRid: Int) async throws {
    let hashA = makeIssue256Hash(index: 30)
    let hashB = makeIssue256Hash(index: 31)
    let idA = try #require(TorrentID(validating: hashA))
    let infoGate = RequestGate()

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        await infoGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hashA)","name":"A","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": \(serverRid),
              "full_update": true,
              "torrents": {
                "\(hashB)": {"hash": "\(hashB)", "name": "B", "state": "uploading"}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/a"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    let inspectorTask = Task {
      try await backend.getTorrents(
        ids: [idA],
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }
    defer { infoGate.open() }
    try await infoGate.waitUntilEntered()

    _ = try await backend.getTorrentDelta(target: .all)
    infoGate.open()

    let fetched = try await inspectorTask.value
    #expect(fetched.isEmpty)
    #expect(try await backend.getSessionStats().torrentCount == 1)
  }

  @Test("incremental sync/maindata without uncached inspector hash does not drop torrent")
  func incrementalSyncWithoutUncachedInspectorHashDoesNotDropTorrent() async throws {
    let hashA = makeIssue256Hash(index: 32)
    let hashB = makeIssue256Hash(index: 33)
    let idA = try #require(TorrentID(validating: hashA))
    let infoGate = RequestGate()

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        await infoGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hashA)","name":"A","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        let rid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first { $0.name == "rid" }?.value
        if rid == "0" {
          return try makeIssue256JSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hashB)": {"hash": "\(hashB)", "name": "B", "state": "uploading"}
                }
              }
              """
          )
        }
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents": {
                "\(hashB)": {"upspeed": 1024}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/a"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let inspectorTask = Task {
      try await backend.getTorrents(
        ids: [idA],
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }
    defer { infoGate.open() }
    try await infoGate.waitUntilEntered()

    _ = try await backend.getRecentlyActiveTorrents()
    infoGate.open()

    let fetched = try await inspectorTask.value
    #expect(fetched.count == 1)
    #expect(fetched.first?.id == idA)
    #expect(fetched.first?.name == "A")
    #expect(try await backend.getSessionStats().torrentCount == 1)
  }

  @Test("incremental sync/maindata removing uncached inspector hash avoids zombie")
  func incrementalSyncRemovingUncachedInspectorHashAvoidsZombie() async throws {
    let hashA = makeIssue256Hash(index: 34)
    let hashB = makeIssue256Hash(index: 36)
    let idA = try #require(TorrentID(validating: hashA))
    let infoGate = RequestGate()

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        await infoGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hashA)","name":"A","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        let rid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first { $0.name == "rid" }?.value
        if rid == "0" {
          return try makeIssue256JSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hashB)": {"hash": "\(hashB)", "name": "B", "state": "uploading"}
                }
              }
              """
          )
        }
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents_removed": ["\(hashA)"]
            }
            """
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/a"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let inspectorTask = Task {
      try await backend.getTorrents(
        ids: [idA],
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }
    defer { infoGate.open() }
    try await infoGate.waitUntilEntered()

    _ = try await backend.getRecentlyActiveTorrents()
    infoGate.open()

    let fetched = try await inspectorTask.value
    #expect(fetched.isEmpty)
    #expect(transport.count(pathSuffix: "/torrents/trackers") == 0)
    #expect(transport.count(pathSuffix: "/torrents/properties") == 0)
    #expect(try await backend.getSessionStats().torrentCount == 1)
  }

  @Test("warm full sync/maindata removing uncached inspector hash avoids zombie")
  func warmFullSyncRemovingUncachedInspectorHashAvoidsZombie() async throws {
    let hashA = makeIssue256Hash(index: 37)
    let hashB = makeIssue256Hash(index: 38)
    let idA = try #require(TorrentID(validating: hashA))
    let infoGate = RequestGate()

    let transport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/info") {
        await infoGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hashA)","name":"A","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "full_update": true,
              "torrents": {
                "\(hashB)": {"hash": "\(hashB)", "name": "B", "state": "uploading"}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/transfer/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"{"dl_info_speed":0,"up_info_speed":0,"dl_info_data":0,"up_info_data":0}"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        return try makeIssue256JSONResponse(url: url, json: "[]")
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/a"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let backend = QBittorrentBackend(profile: makeIssue256Profile(), transport: transport)
    _ = try await backend.getTorrentDelta(target: .all)

    let inspectorTask = Task {
      try await backend.getTorrents(
        ids: [idA],
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }
    defer { infoGate.open() }
    try await infoGate.waitUntilEntered()

    _ = try await backend.getTorrentDelta(target: .all)
    infoGate.open()

    let fetched = try await inspectorTask.value
    #expect(fetched.isEmpty)
    #expect(transport.count(pathSuffix: "/torrents/trackers") == 0)
    #expect(transport.count(pathSuffix: "/torrents/properties") == 0)
    #expect(try await backend.getSessionStats().torrentCount == 1)
  }

  @Test(
    "resolveTrackers skips cache writes across syncGeneration and removal but returns fresh flag"
  )
  func resolveTrackersAcrossSyncGenerationAndRemoval() async throws {
    let hash = makeIssue256Hash(index: 35)
    let id = try #require(TorrentID(validating: hash))
    let trackersJSON = """
      [
        {"url": "** [DHT] **", "status": 0, "msg": "This torrent is private"},
        {"url": "https://tracker.example/announce", "status": 2, "msg": ""}
      ]
      """

    // 1. Speed-only sync/maindata tick during torrents/trackers skips cache writes
    // while still returning freshly decoded trackers and inferredPrivate.
    let syncTrackersGate = RequestGate()
    let syncTransport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        let rid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first { $0.name == "rid" }?.value
        if rid == "0" {
          return try makeIssue256JSONResponse(
            url: url,
            json: """
              {
                "rid": 1,
                "full_update": true,
                "torrents": {
                  "\(hash)": {"hash": "\(hash)", "name": "Priv", "state": "uploading"}
                }
              }
              """
          )
        }
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "torrents": {
                "\(hash)": {"upspeed": 2048}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Priv","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        await syncTrackersGate.arrive()
        return try makeIssue256JSONResponse(url: url, json: trackersJSON)
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/p"}"#)
      }
      return try makeIssue256JSONResponse(url: url, json: "{}")
    }

    let syncBackend = QBittorrentBackend(profile: makeIssue256Profile(), transport: syncTransport)
    _ = try await syncBackend.getTorrentDelta(target: .all)

    let syncInspectTask = Task {
      try await syncBackend.getTorrentDelta(target: .ids([id]))
    }
    defer { syncTrackersGate.open() }
    try await syncTrackersGate.waitUntilEntered()
    _ = try await syncBackend.getRecentlyActiveTorrents()
    syncTrackersGate.open()

    let inspected = try await syncInspectTask.value
    let torrent = try #require(inspected.torrents.first)
    #expect(torrent.isPrivate)
    #expect(!torrent.isPrivateUnknown)
    #expect(torrent.trackerStats.map(\.announce) == ["https://tracker.example/announce"])

    let uncachedList = try await syncBackend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    let listRow = try #require(uncachedList.first)
    #expect(listRow.isPrivateUnknown)
    #expect(listRow.trackerStats.isEmpty)

    // 2. removeTorrents during torrents/trackers drops torrent and skips cache writes.
    let removeTrackersGate = RequestGate()
    let removeTransport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 1,
              "full_update": true,
              "torrents": {
                "\(hash)": {"hash": "\(hash)", "name": "Priv", "state": "uploading"}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/info") {
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"hash":"\#(hash)","name":"Priv","state":"uploading"}]"#
        )
      }
      if url.path.hasSuffix("/torrents/trackers") {
        await removeTrackersGate.arrive()
        return try makeIssue256JSONResponse(url: url, json: trackersJSON)
      }
      if url.path.hasSuffix("/torrents/properties") {
        return try makeIssue256JSONResponse(url: url, json: #"{"save_path":"/p"}"#)
      }
      return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
    }

    let removeBackend = QBittorrentBackend(
      profile: makeIssue256Profile(),
      transport: removeTransport
    )
    _ = try await removeBackend.getTorrentDelta(target: .all)

    let removeInspectTask = Task {
      try await removeBackend.getTorrentDelta(target: .ids([id]))
    }
    defer { removeTrackersGate.open() }
    try await removeTrackersGate.waitUntilEntered()
    try await removeBackend.removeTorrents(ids: [id], deleteLocalData: false)
    removeTrackersGate.open()

    let removedInspect = try await removeInspectTask.value
    #expect(removedInspect.torrents.isEmpty)

    let afterRemoveList = try await removeBackend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    let afterRemoveRow = try #require(afterRemoveList.first)
    #expect(afterRemoveRow.isPrivateUnknown)
    #expect(afterRemoveRow.trackerStats.isEmpty)
  }

  @Test("setFilesPriority guards against clearSession, removeTorrents, and syncGeneration races")
  func setFilesPriorityGuardsSessionAndCacheRaces() async throws {
    let hash = makeIssue256Hash(index: 40)
    let id = try #require(TorrentID(validating: hash))

    // 1. clearSession() during torrents/files throws profileChanged and skips filePrio + cache.
    let clearGate = RequestGate()
    let clearTransport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/files") {
        await clearGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"index":8,"name":"file.mkv","size":10,"progress":0,"priority":1}]"#
        )
      }
      return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
    }

    let clearBackend = QBittorrentBackend(profile: makeIssue256Profile(), transport: clearTransport)
    let clearTask = Task {
      try await clearBackend.setFilesPriority(torrentID: id, fileIndices: [0], priority: .high)
    }
    defer { clearGate.open() }
    try await clearGate.waitUntilEntered()
    await clearBackend.clearSession()
    clearGate.open()

    do {
      try await clearTask.value
      Issue.record("Expected profileChanged after clearSession during setFilesPriority")
    } catch TransmissionRPCError.profileChanged {
      // Expected.
    }
    #expect(clearTransport.count(pathSuffix: "/torrents/filePrio") == 0)
    try await clearBackend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: false)
    #expect(clearTransport.count(pathSuffix: "/torrents/files") == 2)

    // 2. removeTorrents() during torrents/files skips stale file index caching.
    let removeGate = RequestGate()
    let removeTransport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/files") {
        await removeGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"index":4,"name":"file.mkv","size":10,"progress":0,"priority":1}]"#
        )
      }
      return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
    }

    let removeBackend = QBittorrentBackend(
      profile: makeIssue256Profile(),
      transport: removeTransport
    )
    let removeTask = Task {
      try await removeBackend.setFilesPriority(torrentID: id, fileIndices: [0], priority: .high)
    }
    defer { removeGate.open() }
    try await removeGate.waitUntilEntered()
    try await removeBackend.removeTorrents(ids: [id], deleteLocalData: false)
    removeGate.open()
    try await removeTask.value

    try await removeBackend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: false)
    #expect(removeTransport.count(pathSuffix: "/torrents/files") == 2)

    // 3. Concurrent sync/maindata sends filePrio without failing, but skips stale index cache.
    let syncGate = RequestGate()
    let syncTransport = Issue256MockTransport { request in
      let url = try #require(request.url)
      if url.path.hasSuffix("/sync/maindata") {
        return try makeIssue256JSONResponse(
          url: url,
          json: """
            {
              "rid": 2,
              "full_update": true,
              "torrents": {
                "\(hash)": {"hash": "\(hash)", "name": "T", "state": "uploading"}
              }
            }
            """
        )
      }
      if url.path.hasSuffix("/torrents/files") {
        await syncGate.arrive()
        return try makeIssue256JSONResponse(
          url: url,
          json: #"[{"index":3,"name":"file.mkv","size":10,"progress":0,"priority":1}]"#
        )
      }
      return (Data("Ok.".utf8), try makeIssue256HTTPResponse(url: url))
    }

    let syncBackend = QBittorrentBackend(profile: makeIssue256Profile(), transport: syncTransport)
    let syncPrioTask = Task {
      try await syncBackend.setFilesPriority(torrentID: id, fileIndices: [0], priority: .high)
    }
    defer { syncGate.open() }
    try await syncGate.waitUntilEntered()
    _ = try await syncBackend.getTorrentDelta(target: .all)
    syncGate.open()
    try await syncPrioTask.value

    #expect(syncTransport.count(pathSuffix: "/torrents/filePrio") == 1)
    try await syncBackend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: false)
    #expect(syncTransport.count(pathSuffix: "/torrents/files") == 2)
  }
}
