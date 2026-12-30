import Foundation
import PurePTCore
import Testing

private func makeIssue271Hash(index: Int) -> String {
  String(format: "%040x", index + 1)
}

private func makeIssue271Profile(
  host: String = "127.0.0.1",
  port: Int = 8080,
  username: String = "",
  password: String = ""
) -> ServerProfile {
  ServerProfile(
    name: "Issue 271 Test",
    host: host,
    port: port,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: username,
    password: password,
    engine: .qbittorrent
  )
}

private func makeIssue271HTTPResponse(
  url: URL,
  statusCode: Int = 200,
  headers: [String: String] = ["Content-Type": "application/json"]
) throws -> HTTPURLResponse {
  try #require(
    HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )
  )
}

private func makeIssue271TorrentJSON(
  hash: String,
  name: String = "Sample",
  state: String = "downloading",
  tracker: String = "",
  trackersCount: Int = 1
) -> String {
  """
  {
    "hash": "\(hash)",
    "name": "\(name)",
    "state": "\(state)",
    "progress": 0.5,
    "size": 1024,
    "amount_left": 512,
    "dlspeed": 100,
    "upspeed": 50,
    "ratio": 1.0,
    "uploaded": 1024,
    "downloaded": 1024,
    "eta": 10,
    "save_path": "/downloads",
    "added_on": 1700000000,
    "tracker": "\(tracker)",
    "trackers_count": \(trackersCount)
  }
  """
}

private func makeIssue271TrackersJSON(url: String = "https://tracker.example/announce") -> String {
  """
  [
    {"url": "\(url)", "status": 2, "msg": "", "num_peers": 5, "num_seeds": 2, "num_leeches": 3}
  ]
  """
}

private func makeIssue271PropertiesJSON(
  pieceSize: Int64 = 262_144,
  piecesNum: Int = 12
) -> String {
  """
  {
    "save_path": "/downloads",
    "piece_size": \(pieceSize),
    "pieces_num": \(piecesNum),
    "is_private": true
  }
  """
}

private struct Issue271GateTimeoutError: Error, CustomStringConvertible {
  let description: String
}

private final class Issue271SessionCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func nextCookie() -> String {
    lock.withLock {
      value += 1
      return "sid-\(value)"
    }
  }
}

/// Deterministic lock-based barrier that waits until a target arrival count is reached.
private final class Issue271RequestBarrier: @unchecked Sendable {
  private let lock = NSLock()
  private var arrivedCount = 0
  private var isOpen = false
  private var countWaiters:
    [(id: UUID, target: Int, continuation: CheckedContinuation<Void, Error>)]
  private var gateWaiters: [UUID: CheckedContinuation<Void, Error>]

  init(initiallyOpen: Bool = false) {
    self.isOpen = initiallyOpen
    self.countWaiters = []
    self.gateWaiters = [:]
  }

  func arriveAndWait() async throws {
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        arrivedCount += 1
        let reached = countWaiters.filter { arrivedCount >= $0.target }
        countWaiters.removeAll { arrivedCount >= $0.target }
        if isOpen {
          lock.unlock()
          for waiter in reached { waiter.continuation.resume() }
          continuation.resume()
          return
        }
        if Task.isCancelled {
          lock.unlock()
          for waiter in reached { waiter.continuation.resume() }
          continuation.resume(throwing: CancellationError())
          return
        }
        gateWaiters[waiterID] = continuation
        lock.unlock()
        for waiter in reached { waiter.continuation.resume() }
      }
    } onCancel: {
      let cancelled = lock.withLock { gateWaiters.removeValue(forKey: waiterID) }
      cancelled?.resume(throwing: CancellationError())
    }
  }

  func waitUntilArrived(count: Int, timeout: Duration = .seconds(60)) async throws {
    let waiterID = UUID()
    let alreadyReached = lock.withLock { arrivedCount >= count }
    if alreadyReached { return }

    let timeoutTask = Task {
      try? await Task.sleep(for: timeout)
      let expired: CheckedContinuation<Void, Error>? = self.lock.withLock {
        guard let idx = self.countWaiters.firstIndex(where: { $0.id == waiterID }) else {
          return nil
        }
        return self.countWaiters.remove(at: idx).continuation
      }
      expired?.resume(
        throwing: Issue271GateTimeoutError(
          description: "Timed out waiting for \(count) arrivals (got \(self.arrivals()))"
        )
      )
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        if arrivedCount >= count {
          lock.unlock()
          continuation.resume()
          return
        }
        countWaiters.append((id: waiterID, target: count, continuation: continuation))
        lock.unlock()
      }
    } onCancel: {
      let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
        guard let idx = countWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
        return countWaiters.remove(at: idx).continuation
      }
      cancelled?.resume(throwing: CancellationError())
    }
  }

  func open() {
    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
      isOpen = true
      let pending = Array(gateWaiters.values)
      gateWaiters.removeAll()
      return pending
    }
    for waiter in waiters { waiter.resume() }
  }

  func reset(closed: Bool = true) {
    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
      arrivedCount = 0
      isOpen = !closed
      let pending = Array(gateWaiters.values)
      gateWaiters.removeAll()
      return pending
    }
    for waiter in waiters { waiter.resume(throwing: CancellationError()) }
  }

  func arrivals() -> Int {
    lock.withLock { arrivedCount }
  }
}

private final class Issue271MockTransport: RPCTransport, @unchecked Sendable {
  struct Snapshot: Sendable {
    let loginCount: Int
    let countByEndpoint: [String: Int]
    let requestedHashesByEndpoint: [String: [String]]
    let cookiesByEndpoint: [String: [String?]]
    let peakConcurrencyByEndpoint: [String: Int]
    let peakInspectorConcurrency: Int
  }

  private static let inspectorEndpoints: Set<String> = [
    "torrents/trackers",
    "torrents/properties",
    "torrents/files",
    "sync/torrentPeers",
    "torrents/pieceStates",
  ]

  private let lock = NSLock()
  private var loginCount = 0
  private var countByEndpoint: [String: Int] = [:]
  private var inFlightByEndpoint: [String: Int] = [:]
  private var peakConcurrencyByEndpoint: [String: Int] = [:]
  private var inFlightInspector = 0
  private var peakInspectorConcurrency = 0
  private var requestedHashesByEndpoint: [String: [String]] = [:]
  private var cookiesByEndpoint: [String: [String?]] = [:]

  private let handler:
    @Sendable (URLRequest, String, String?) async throws -> (Data, HTTPURLResponse)

  init(
    handler:
      @escaping @Sendable (URLRequest, String, String?) async throws -> (
        Data, HTTPURLResponse
      )
  ) {
    self.handler = handler
  }

  func snapshot() -> Snapshot {
    lock.withLock {
      Snapshot(
        loginCount: loginCount,
        countByEndpoint: countByEndpoint,
        requestedHashesByEndpoint: requestedHashesByEndpoint,
        cookiesByEndpoint: cookiesByEndpoint,
        peakConcurrencyByEndpoint: peakConcurrencyByEndpoint,
        peakInspectorConcurrency: peakInspectorConcurrency
      )
    }
  }

  func resetCounters() {
    lock.withLock {
      loginCount = 0
      countByEndpoint.removeAll()
      requestedHashesByEndpoint.removeAll()
      cookiesByEndpoint.removeAll()
      peakConcurrencyByEndpoint.removeAll()
      peakInspectorConcurrency = 0
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let endpoint = Self.extractEndpoint(from: url)
    let hash = URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first(where: { $0.name == "hash" })?
      .value
    let cookie = request.value(forHTTPHeaderField: "Cookie")
    let isInspector = Self.inspectorEndpoints.contains(endpoint)

    lock.withLock {
      if endpoint == "auth/login" {
        loginCount += 1
      }
      countByEndpoint[endpoint, default: 0] += 1
      let nextInFlight = inFlightByEndpoint[endpoint, default: 0] + 1
      inFlightByEndpoint[endpoint] = nextInFlight
      peakConcurrencyByEndpoint[endpoint] = max(
        peakConcurrencyByEndpoint[endpoint, default: 0],
        nextInFlight
      )
      if isInspector {
        inFlightInspector += 1
        peakInspectorConcurrency = max(peakInspectorConcurrency, inFlightInspector)
      }
      if let hash {
        requestedHashesByEndpoint[endpoint, default: []].append(hash)
      }
      cookiesByEndpoint[endpoint, default: []].append(cookie)
    }

    defer {
      lock.withLock {
        inFlightByEndpoint[endpoint] = max(0, inFlightByEndpoint[endpoint, default: 1] - 1)
        if isInspector {
          inFlightInspector = max(0, inFlightInspector - 1)
        }
      }
    }

    return try await handler(request, endpoint, hash)
  }

  private static func extractEndpoint(from url: URL) -> String {
    let prefix = "/api/v2/"
    guard let range = url.path.range(of: prefix) else {
      return url.path
    }
    return String(url.path[range.upperBound...])
  }
}

@Suite("Issue #271 qBittorrent Tracker Probe & Inspector Concurrency Tests")
struct Issue271QBitConcurrencyTests {
  @Test("probeTrackersForSnapshots runs up to maxTrackerProbesPerSync concurrently and dedupes")
  func trackerProbesRunConcurrentlyWithCapAndDeduplication() async throws {
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let eligible = (0..<12).map { makeIssue271Hash(index: $0) }
    let stoppedHash = makeIssue271Hash(index: 99)
    let torrentItems: [String] =
      [makeIssue271TorrentJSON(hash: stoppedHash, state: "pausedDL")]
      + eligible.map { makeIssue271TorrentJSON(hash: $0) }
      + [makeIssue271TorrentJSON(hash: eligible[0])]
    let infoJSON = "[\(torrentItems.joined(separator: ","))]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      default:
        Issue.record("Unexpected endpoint: \(endpoint)")
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let fetchTask = Task {
      try await backend.getTorrents(
        ids: nil,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }

    try await barrier.waitUntilArrived(count: cap)
    barrier.open()
    let torrents = try await fetchTask.value
    let snap = transport.snapshot()

    #expect(torrents.count == 14)
    #expect(snap.countByEndpoint["torrents/trackers"] == cap)
    #expect(snap.peakConcurrencyByEndpoint["torrents/trackers"] == cap)
    let probedHashes = Set(snap.requestedHashesByEndpoint["torrents/trackers"] ?? [])
    #expect(probedHashes == Set(eligible.prefix(cap)))
    #expect(!probedHashes.contains(stoppedHash))
  }

  @Test("probeTrackersForSnapshots coalesces concurrent 403 re-auth into a single login")
  func trackerProbesCoalesceSingleFlightLoginAnd403Reauth() async throws {
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let sessionCounter = Issue271SessionCounter()
    let expiredBarrier = Issue271RequestBarrier()
    defer { expiredBarrier.open() }

    let hashes = (0..<cap).map { makeIssue271Hash(index: $0) }
    let infoJSON = "[\(hashes.map { makeIssue271TorrentJSON(hash: $0) }.joined(separator: ","))]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "auth/login":
        let cookieValue = sessionCounter.nextCookie()
        return (
          Data("Ok.".utf8),
          try makeIssue271HTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=\(cookieValue); Path=/; HttpOnly"]
          )
        )
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        if request.value(forHTTPHeaderField: "Cookie") == "SID=sid-1" {
          try await expiredBarrier.arriveAndWait()
          return (Data(), try makeIssue271HTTPResponse(url: url, statusCode: 403))
        }
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(
      profile: makeIssue271Profile(username: "admin", password: "secret"),
      transport: transport
    )

    // Initial login establishes sid-1 on torrents/info; then all 8 tracker probes hit 403
    // simultaneously and must coalesce into a single re-auth login (sid-2).
    let task = Task {
      try await backend.getTorrents(
        ids: nil,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }
    try await expiredBarrier.waitUntilArrived(count: cap)
    expiredBarrier.open()
    let torrents = try await task.value
    #expect(torrents.count == cap)

    let snap = transport.snapshot()
    #expect(snap.loginCount == 2)
    let cookies = snap.cookiesByEndpoint["torrents/trackers"] ?? []
    #expect(cookies.filter { $0 == "SID=sid-1" }.count == cap)
    #expect(cookies.filter { $0 == "SID=sid-2" }.count == cap)
  }

  @Test("probeTrackersForSnapshots rolls back cooldown entries on cancellation")
  func trackerProbesRollbackCooldownOnCancellation() async throws {
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let hashes = (0..<cap).map { makeIssue271Hash(index: $0) }
    let infoJSON = "[\(hashes.map { makeIssue271TorrentJSON(hash: $0) }.joined(separator: ","))]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let firstTask = Task {
      try await backend.getTorrents(
        ids: nil,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }

    try await barrier.waitUntilArrived(count: cap)
    firstTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await firstTask.value
    }

    // Immediate retry should re-probe all 8 hashes because cancellation cleared cooldown entries.
    barrier.reset(closed: false)
    transport.resetCounters()
    let retryTorrents = try await backend.getTorrents(
      ids: nil,
      includeFiles: false,
      includeFileStats: nil,
      includePeers: false,
      includePieces: false
    )
    #expect(retryTorrents.count == cap)
    #expect(transport.snapshot().countByEndpoint["torrents/trackers"] == cap)
  }

  @Test("probeTrackersForSnapshots rejects stale profile updates with profileChanged")
  func trackerProbesGuardProfileEpochChange() async throws {
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let hashes = (0..<4).map { makeIssue271Hash(index: $0) }
    let infoJSON = "[\(hashes.map { makeIssue271TorrentJSON(hash: $0) }.joined(separator: ","))]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let task = Task {
      try await backend.getTorrents(
        ids: nil,
        includeFiles: false,
        includeFileStats: nil,
        includePeers: false,
        includePieces: false
      )
    }

    try await barrier.waitUntilArrived(count: hashes.count)
    await backend.updateProfile(makeIssue271Profile(host: "127.0.0.2"))
    barrier.open()

    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await task.value
    }
  }

  @Test("fetchInspectorTorrents runs all 5 per-torrent GETs concurrently")
  func inspectorFetchesAllFiveEndpointsConcurrently() async throws {
    let hash = makeIssue271Hash(index: 1)
    let id = TorrentID(hash)
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let infoJSON = "[\(makeIssue271TorrentJSON(hash: hash, name: "Movie"))]"
    let filesJSON = """
      [{"index":0,"name":"Movie/video.mkv","size":1024,"progress":0.5,"priority":1}]
      """
    let peersJSON = """
      {"peers":{"1.2.3.4:51413":{"ip":"1.2.3.4","port":51413,"client":"qB 5.2","progress":1.0}}}
      """
    let pieceStatesJSON = "[2,2,0,1]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/properties":
        try await barrier.arriveAndWait()
        return (
          Data(makeIssue271PropertiesJSON(pieceSize: 262_144, piecesNum: 4).utf8),
          try makeIssue271HTTPResponse(url: url)
        )
      case "torrents/files":
        try await barrier.arriveAndWait()
        return (Data(filesJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "sync/torrentPeers":
        try await barrier.arriveAndWait()
        return (Data(peersJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/pieceStates":
        try await barrier.arriveAndWait()
        return (Data(pieceStatesJSON.utf8), try makeIssue271HTTPResponse(url: url))
      default:
        Issue.record("Unexpected endpoint: \(endpoint)")
        return (Data("{}".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let task = Task {
      try await backend.getTorrents(
        ids: [id],
        includeFiles: true,
        includeFileStats: true,
        includePeers: true,
        includePieces: true
      )
    }

    try await barrier.waitUntilArrived(count: 5)
    barrier.open()
    let torrents = try await task.value
    let snap = transport.snapshot()

    #expect(snap.peakInspectorConcurrency == 5)
    let torrent = try #require(torrents.first)
    #expect(torrent.id == id)
    #expect(torrent.trackerStats.count == 1)
    #expect(torrent.pieceCount == 4)
    #expect(torrent.pieceSize == 262_144)
    #expect(torrent.files.count == 1)
    #expect(torrent.fileStats.count == 1)
    #expect(torrent.peers.count == 1)
    #expect(torrent.pieces != nil)
  }

  @Test("fetchInspectorTorrents bounds multi-torrent concurrency to maxConcurrentFileListRequests")
  func inspectorBoundsMultiTorrentConcurrency() async throws {
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let hashes = (0..<3).map { makeIssue271Hash(index: $0) }
    let ids = hashes.map { TorrentID($0) }
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let infoJSON = "[\(hashes.map { makeIssue271TorrentJSON(hash: $0) }.joined(separator: ","))]"

    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/properties":
        try await barrier.arriveAndWait()
        return (
          Data(makeIssue271PropertiesJSON().utf8),
          try makeIssue271HTTPResponse(url: url)
        )
      case "torrents/files":
        try await barrier.arriveAndWait()
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      case "sync/torrentPeers":
        try await barrier.arriveAndWait()
        return (Data("{\"peers\":{}}".utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/pieceStates":
        try await barrier.arriveAndWait()
        return (Data("[2,2]".utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("{}".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let task = Task {
      try await backend.getTorrents(
        ids: ids,
        includeFiles: true,
        includeFileStats: true,
        includePeers: true,
        includePieces: true
      )
    }

    try await barrier.waitUntilArrived(count: cap)
    #expect(transport.snapshot().peakInspectorConcurrency == cap)
    barrier.open()

    let torrents = try await task.value
    #expect(torrents.count == 3)
    #expect(transport.snapshot().peakInspectorConcurrency <= cap)
  }

  @Test(
    "fetchInspectorTorrents reuses cached properties when piecesNum > 0 and refetches otherwise")
  func inspectorCachesImmutablePropertiesWhenPiecesNumPositive() async throws {
    let validHash = makeIssue271Hash(index: 1)
    let zeroHash = makeIssue271Hash(index: 2)
    let negativeHash = makeIssue271Hash(index: 3)
    let ids = [TorrentID(validHash), TorrentID(zeroHash), TorrentID(negativeHash)]
    let infoJSON = """
      [
        \(makeIssue271TorrentJSON(hash: validHash)),
        \(makeIssue271TorrentJSON(hash: zeroHash)),
        \(makeIssue271TorrentJSON(hash: negativeHash))
      ]
      """

    let transport = Issue271MockTransport { request, endpoint, hash in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/properties":
        let piecesNum: Int
        if hash == validHash {
          piecesNum = 16
        } else if hash == zeroHash {
          piecesNum = 0
        } else {
          piecesNum = -1
        }
        return (
          Data(makeIssue271PropertiesJSON(pieceSize: 524_288, piecesNum: piecesNum).utf8),
          try makeIssue271HTTPResponse(url: url)
        )
      case "torrents/pieceStates":
        return (Data("[2,2,0,0]".utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)

    let first = try await backend.getTorrents(
      ids: ids,
      includeFiles: false,
      includeFileStats: false,
      includePeers: false,
      includePieces: true
    )
    #expect(first.count == 3)
    #expect(first[0].pieceCount == 16)
    #expect(first[0].pieceSize == 524_288)
    #expect(transport.snapshot().countByEndpoint["torrents/properties"] == 3)

    let second = try await backend.getTorrents(
      ids: ids,
      includeFiles: false,
      includeFileStats: false,
      includePeers: false,
      includePieces: true
    )
    #expect(second.count == 3)
    #expect(second[0].pieceCount == 16)
    #expect(second[0].pieceSize == 524_288)
    let propHashes = transport.snapshot().requestedHashesByEndpoint["torrents/properties"] ?? []
    #expect(propHashes.filter { $0 == validHash }.count == 1)
    #expect(propHashes.filter { $0 == zeroHash }.count == 2)
    #expect(propHashes.filter { $0 == negativeHash }.count == 2)
    #expect(transport.snapshot().countByEndpoint["torrents/pieceStates"] == 6)
  }

  @Test("fetchInspectorTorrents coalesces concurrent 403 re-auth into a single login")
  func inspectorCoalesces403Reauth() async throws {
    let hash = makeIssue271Hash(index: 1)
    let id = TorrentID(hash)
    let sessionCounter = Issue271SessionCounter()
    let expiredBarrier = Issue271RequestBarrier()
    defer { expiredBarrier.open() }

    let torrentJSON = makeIssue271TorrentJSON(
      hash: hash,
      tracker: "https://tracker.example/announce"
    )
    let syncJSON = """
      {
        "rid": 1,
        "full_update": true,
        "torrents": {
          "\(hash)": \(torrentJSON)
        }
      }
      """
    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      if endpoint == "auth/login" {
        let cookieValue = sessionCounter.nextCookie()
        return (
          Data("Ok.".utf8),
          try makeIssue271HTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=\(cookieValue); Path=/; HttpOnly"]
          )
        )
      }
      if endpoint == "sync/maindata" {
        return (Data(syncJSON.utf8), try makeIssue271HTTPResponse(url: url))
      }
      if request.value(forHTTPHeaderField: "Cookie") == "SID=sid-1" {
        try await expiredBarrier.arriveAndWait()
        return (Data(), try makeIssue271HTTPResponse(url: url, statusCode: 403))
      }
      switch endpoint {
      case "torrents/trackers":
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/properties":
        return (Data(makeIssue271PropertiesJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/files":
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      case "sync/torrentPeers":
        return (Data("{\"peers\":{}}".utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/pieceStates":
        return (Data("[2,2]".utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("{}".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(
      profile: makeIssue271Profile(username: "admin", password: "secret"),
      transport: transport
    )
    // Prime snapshot cache via sync/maindata (establishing sid-1 with zero tracker probes).
    _ = try await backend.getTorrentDelta(target: .all)
    #expect(transport.snapshot().loginCount == 1)

    // All 5 inspector GETs now run concurrently on sid-1, hit 403 together, and coalesce
    // into a single re-auth login (sid-2).
    let inspectorTask = Task {
      try await backend.getTorrents(
        ids: [id],
        includeFiles: true,
        includeFileStats: true,
        includePeers: true,
        includePieces: true
      )
    }
    try await expiredBarrier.waitUntilArrived(count: 5)
    expiredBarrier.open()
    let torrents = try await inspectorTask.value
    #expect(torrents.count == 1)
    let snap = transport.snapshot()
    #expect(snap.loginCount == 2)
    for endpoint in [
      "torrents/trackers",
      "torrents/properties",
      "torrents/files",
      "sync/torrentPeers",
      "torrents/pieceStates",
    ] {
      let cookies = snap.cookiesByEndpoint[endpoint] ?? []
      #expect(cookies.filter { $0 == "SID=sid-1" }.count == 1)
      #expect(cookies.filter { $0 == "SID=sid-2" }.count == 1)
    }
  }

  @Test("fetchInspectorTorrents cleans up on cancellation and profile change")
  func inspectorCancellationAndProfileChangeCleanup() async throws {
    let hash = makeIssue271Hash(index: 1)
    let id = TorrentID(hash)
    let barrier = Issue271RequestBarrier()
    defer { barrier.open() }

    let infoJSON = "[\(makeIssue271TorrentJSON(hash: hash))]"
    let transport = Issue271MockTransport { request, endpoint, _ in
      let url = try #require(request.url)
      switch endpoint {
      case "torrents/info":
        return (Data(infoJSON.utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/trackers":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271TrackersJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/properties":
        try await barrier.arriveAndWait()
        return (Data(makeIssue271PropertiesJSON().utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/files":
        try await barrier.arriveAndWait()
        return (Data("[]".utf8), try makeIssue271HTTPResponse(url: url))
      case "sync/torrentPeers":
        try await barrier.arriveAndWait()
        return (Data("{\"peers\":{}}".utf8), try makeIssue271HTTPResponse(url: url))
      case "torrents/pieceStates":
        try await barrier.arriveAndWait()
        return (Data("[2,2]".utf8), try makeIssue271HTTPResponse(url: url))
      default:
        return (Data("{}".utf8), try makeIssue271HTTPResponse(url: url))
      }
    }

    let backend = QBittorrentBackend(profile: makeIssue271Profile(), transport: transport)
    let cancelledTask = Task {
      try await backend.getTorrents(
        ids: [id],
        includeFiles: true,
        includeFileStats: true,
        includePeers: true,
        includePieces: true
      )
    }
    try await barrier.waitUntilArrived(count: 5)
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }

    barrier.reset(closed: true)
    let profileTask = Task {
      try await backend.getTorrents(
        ids: [id],
        includeFiles: true,
        includeFileStats: true,
        includePeers: true,
        includePieces: true
      )
    }
    try await barrier.waitUntilArrived(count: 5)
    await backend.updateProfile(makeIssue271Profile(host: "127.0.0.2"))
    barrier.open()
    await #expect(throws: TransmissionRPCError.profileChanged) {
      _ = try await profileTask.value
    }

    barrier.open()
    let recovered = try await backend.getTorrents(
      ids: [id],
      includeFiles: true,
      includeFileStats: true,
      includePeers: true,
      includePieces: true
    )
    #expect(recovered.count == 1)
  }
}
