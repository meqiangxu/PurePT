import Foundation
import PurePTCore
import Testing

private final class DelayedQBitFileListTransport: RPCTransport, @unchecked Sendable {
  struct Stats: Sendable {
    let totalRequests: Int
    let fileListRequests: Int
    let loginRequests: Int
    let peakTotalConcurrency: Int
    let peakFileListConcurrency: Int
    let cancelledFileListRequests: Int
    let requestedHosts: [String]
    let requestedCookiesForFileLists: [String?]
  }

  private let lock = NSLock()
  private var inFlightTotal = 0
  private var inFlightFileLists = 0
  private var peakTotalConcurrency = 0
  private var peakFileListConcurrency = 0
  private var totalRequests = 0
  private var fileListRequests = 0
  private var loginRequests = 0
  private var cancelledFileListRequests = 0
  private var requestedHosts: [String] = []
  private var requestedCookiesForFileLists: [String?] = []

  private var targetInFlightThreshold: Int?
  private var thresholdContinuation: CheckedContinuation<Void, Never>?
  private var isGated = false
  private var gateWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

  private let handler: @Sendable (URLRequest, String?) async throws -> (Data, HTTPURLResponse)

  init(
    gated: Bool = false,
    handler: @escaping @Sendable (URLRequest, String?) async throws -> (Data, HTTPURLResponse)
  ) {
    self.isGated = gated
    self.handler = handler
  }

  func stats() -> Stats {
    lock.withLock {
      Stats(
        totalRequests: totalRequests,
        fileListRequests: fileListRequests,
        loginRequests: loginRequests,
        peakTotalConcurrency: peakTotalConcurrency,
        peakFileListConcurrency: peakFileListConcurrency,
        cancelledFileListRequests: cancelledFileListRequests,
        requestedHosts: requestedHosts,
        requestedCookiesForFileLists: requestedCookiesForFileLists
      )
    }
  }

  func waitUntilFileListInFlight(reaches count: Int) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      lock.lock()
      if inFlightFileLists >= count {
        lock.unlock()
        continuation.resume()
        return
      }
      targetInFlightThreshold = count
      thresholdContinuation = continuation
      lock.unlock()
    }
  }

  func openGate() {
    let waiters: [CheckedContinuation<Void, Error>] = lock.withLock {
      isGated = false
      let pending = Array(gateWaiters.values)
      gateWaiters.removeAll()
      return pending
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func waitForGateIfNeeded() async throws {
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        if !isGated {
          lock.unlock()
          continuation.resume()
          return
        }
        if Task.isCancelled {
          lock.unlock()
          continuation.resume(throwing: CancellationError())
          return
        }
        gateWaiters[waiterID] = continuation
        lock.unlock()
      }
    } onCancel: {
      let cancelledWaiter: CheckedContinuation<Void, Error>? = lock.withLock {
        gateWaiters.removeValue(forKey: waiterID)
      }
      cancelledWaiter?.resume(throwing: CancellationError())
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    let path = url.path
    let isFileList = path.hasSuffix("/torrents/files")
    let isLogin = path.hasSuffix("/auth/login")
    let hash = URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first(where: { $0.name == "hash" })?
      .value
    let hostPort = "\(url.host ?? ""):\(url.port ?? 0)"
    let cookie = request.value(forHTTPHeaderField: "Cookie")

    let toResumeThreshold: CheckedContinuation<Void, Never>? = lock.withLock {
      totalRequests += 1
      inFlightTotal += 1
      peakTotalConcurrency = max(peakTotalConcurrency, inFlightTotal)
      requestedHosts.append(hostPort)
      if isLogin {
        loginRequests += 1
      }
      if isFileList {
        fileListRequests += 1
        inFlightFileLists += 1
        peakFileListConcurrency = max(peakFileListConcurrency, inFlightFileLists)
        requestedCookiesForFileLists.append(cookie)
        if let target = targetInFlightThreshold, inFlightFileLists >= target {
          let pending = thresholdContinuation
          thresholdContinuation = nil
          targetInFlightThreshold = nil
          return pending
        }
      }
      return nil
    }
    toResumeThreshold?.resume()

    defer {
      lock.withLock {
        inFlightTotal -= 1
        if isFileList {
          inFlightFileLists -= 1
        }
      }
    }

    do {
      if isFileList {
        try await waitForGateIfNeeded()
      }
      return try await handler(request, hash)
    } catch is CancellationError {
      if isFileList {
        lock.withLock {
          cancelledFileListRequests += 1
        }
      }
      throw CancellationError()
    }
  }
}

private func makeIssue176HTTPResponse(
  url: URL,
  statusCode: Int = 200,
  headers: [String: String] = [:]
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

private func makeIssue176Hash(index: Int) -> String {
  String(format: "%040x", index + 1)
}

private func makeIssue176Profile(
  host: String = "127.0.0.1",
  port: Int = 8080,
  username: String = "",
  password: String = ""
) -> ServerProfile {
  ServerProfile(
    name: "qB-\(host):\(port)",
    host: host,
    port: port,
    rpcPath: "/api/v2",
    useHTTPS: false,
    username: username,
    password: password,
    engine: .qbittorrent
  )
}

@Suite("Issue #176 qBittorrent File-List Bounded Concurrency Tests")
struct Issue176QBitFileListConcurrencyTests {
  @Test("201 IDs complete with bounded concurrency, sorted mapping, and deduplication")
  func boundedConcurrencyAndCompleteMappingFor201IDs() async throws {
    let ids = (0..<201).map { TorrentID(makeIssue176Hash(index: $0)) }
    let indexByHash = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1.rawValue, $0) })

    let transport = DelayedQBitFileListTransport { request, hash in
      let url = try #require(request.url)
      try await Task.sleep(for: .milliseconds(8))
      let resolvedHash = try #require(hash)
      let idx = try #require(indexByHash[resolvedHash])
      // Return unsorted indices (1 before 0) to confirm per-ID sorting is preserved.
      let json = """
        [
          {
            "index":1,"name":"Release-\(idx)/sample.mkv",
            "size":\(500 + idx),"progress":0.5,"priority":1
          },
          {
            "index":0,"name":"Release-\(idx)/movie.mkv",
            "size":\(1000 + idx),"progress":1.0,"priority":1
          }
        ]
        """
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: makeIssue176Profile(),
      transport: transport
    )

    let mapped = try await backend.getTorrentFileLists(ids: ids)
    let stats = transport.stats()

    #expect(mapped.count == 201)
    #expect(stats.fileListRequests == 201)
    #expect(stats.peakFileListConcurrency >= 2)
    #expect(stats.peakFileListConcurrency <= QBittorrentBackend.maxConcurrentFileListRequests)
    #expect(stats.peakTotalConcurrency <= QBittorrentBackend.maxConcurrentFileListRequests)

    for (idx, id) in ids.enumerated() {
      let files = try #require(mapped[id])
      #expect(files.count == 2)
      #expect(files[0].name == "Release-\(idx)/movie.mkv")
      #expect(files[0].length == Int64(1000 + idx))
      #expect(files[0].bytesCompleted == Int64(1000 + idx))
      #expect(files[1].name == "Release-\(idx)/sample.mkv")
      #expect(files[1].length == Int64(500 + idx))
    }

    // Duplicate IDs should only trigger one request per unique hash.
    let beforeDupCount = transport.stats().fileListRequests
    let duplicatedInput = [ids[0], ids[1], ids[0], ids[2], ids[1]]
    let dedupMapped = try await backend.getTorrentFileLists(ids: duplicatedInput)
    #expect(dedupMapped.count == 3)
    #expect(transport.stats().fileListRequests - beforeDupCount == 3)
  }

  @Test("A slow collision scan preserves newer file indices for wanted changes")
  func collisionScanPreservesNewerFileIndices() async throws {
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let ids = (0...cap).map { TorrentID(makeIssue176Hash(index: $0)) }
    let siblings = DelayedQBitFileListTransport(gated: true) { request, _ in
      let url = try #require(request.url)
      return (Data("[]".utf8), try makeIssue176HTTPResponse(url: url))
    }
    let transport = DelayedQBitFileListTransport { request, hash in
      let url = try #require(request.url)
      if url.path.hasSuffix("/torrents/filePrio") {
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(body.split(separator: "&").contains("id=5"))
        return (Data("Ok.".utf8), try makeIssue176HTTPResponse(url: url))
      }
      if hash != ids[0].rawValue {
        let (data, response) = try await siblings.data(for: request)
        return (data, try #require(response as? HTTPURLResponse))
      }
      // The first response has no metadata. The next fetch sees a sparse wire index.
      let json =
        siblings.stats().fileListRequests < cap
        ? "[]" : #"[{"index":5,"name":"movie.mkv","size":512,"progress":0,"priority":1}]"#
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }
    let backend = QBittorrentBackend(profile: makeIssue176Profile(), transport: transport)
    let scan = Task { try await backend.getTorrentFileLists(ids: ids) }
    defer { siblings.openGate() }

    // Only the first ID can finish and free a slot for the last sibling.
    let deadline = ContinuousClock.now + .seconds(5)
    while siblings.stats().fileListRequests < cap && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(siblings.stats().fileListRequests == cap)
    try await backend.setFilesPriority(torrentID: ids[0], fileIndices: [0], priority: .high)
    siblings.openGate()
    let files = try await scan.value
    #expect(files[ids[0]] == [])
    try await backend.setFilesWanted(torrentID: ids[0], fileIndices: [0], wanted: false)
    #expect(transport.stats().totalRequests == ids.count + 3)
  }

  @Test(
    "A sparse collision result fills missing or empty file indices even if a sibling fails",
    arguments: [false, true], [false, true]
  )
  func collisionScanSuppliesMissingIndices(initiallyEmpty: Bool, siblingFails: Bool) async throws {
    actor Transport: RPCTransport {
      var reads = 0
      var body: String?
      let emptyFirst: Bool
      let target: TorrentID
      let siblings = DelayedQBitFileListTransport(gated: true) { request, _ in
        let url = try #require(request.url)
        return (Data(), try makeIssue176HTTPResponse(url: url, statusCode: 500))
      }

      init(emptyFirst: Bool, target: TorrentID) {
        self.emptyFirst = emptyFirst
        self.target = target
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let ok = try makeIssue176HTTPResponse(url: url)
        if url.path.hasSuffix("/torrents/filePrio") {
          body = String(decoding: try #require(request.httpBody), as: UTF8.self)
          return (Data("Ok.".utf8), ok)
        }
        let hash = URLComponents(url: url, resolvingAgainstBaseURL: false)?
          .queryItems?.first { $0.name == "hash" }?.value
        if hash != target.rawValue {
          return try await siblings.data(for: request)
        }
        reads += 1
        if emptyFirst && reads == 1 { return (Data("[]".utf8), ok) }
        if reads > (emptyFirst ? 2 : 1) {
          return (Data(), try makeIssue176HTTPResponse(url: url, statusCode: 500))
        }
        let json = """
          [
            {"index":1,"name":"first.mkv","size":512,"progress":0,"priority":1},
            {"index":5,"name":"movie.mkv","size":512,"progress":0,"priority":1}
          ]
          """
        return (Data(json.utf8), ok)
      }
    }

    let id = TorrentID(makeIssue176Hash(index: 0))
    let transport = Transport(emptyFirst: initiallyEmpty, target: id)
    let backend = QBittorrentBackend(profile: makeIssue176Profile(), transport: transport)
    if initiallyEmpty {
      try await backend.setFilesPriority(torrentID: id, fileIndices: [0], priority: .high)
    }
    if siblingFails {
      let cap = QBittorrentBackend.maxConcurrentFileListRequests
      let ids = (0...cap).map { TorrentID(makeIssue176Hash(index: $0)) }
      let scan = Task { try await backend.getTorrentFileLists(ids: ids) }
      let siblings = transport.siblings
      defer { siblings.openGate() }
      // The last sibling starts only after the target's result has been consumed.
      let deadline = ContinuousClock.now + .seconds(5)
      while siblings.stats().fileListRequests < cap && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      try #require(siblings.stats().fileListRequests == cap)
      siblings.openGate()
      do {
        _ = try await scan.value
        Issue.record("The collision scan must fail when any sibling fails")
      } catch TransmissionRPCError.httpError(statusCode: 500, message: _) {
        // Expected. The caller must not receive a partial collision result.
      }
    } else {
      let files = try await backend.getTorrentFileLists(ids: [id])
      #expect(files[id]?.last?.name == "movie.mkv")
    }
    try await backend.setFilesWanted(torrentID: id, fileIndices: [1], wanted: false)
    let body = try #require(await transport.body)
    #expect(body.split(separator: "&").contains("id=5"))
    #expect(await transport.reads == (initiallyEmpty ? 2 : 1))
  }

  @Test("A pending collision scan cannot restore indices evicted by removal")
  func removalInvalidatesPendingFileIndices() async throws {
    let id = TorrentID(makeIssue176Hash(index: 0))
    let transport = DelayedQBitFileListTransport(gated: true) { request, _ in
      let url = try #require(request.url)
      let json = #"[{"index":5,"name":"movie.mkv","size":512,"progress":0,"priority":1}]"#
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }
    let backend = QBittorrentBackend(profile: makeIssue176Profile(), transport: transport)
    let scan = Task { try await backend.getTorrentFileLists(ids: [id]) }
    defer { transport.openGate() }
    let deadline = ContinuousClock.now + .seconds(5)
    while transport.stats().fileListRequests == 0 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(transport.stats().fileListRequests == 1)
    try await backend.removeTorrents(ids: [id], deleteLocalData: false)
    transport.openGate()
    _ = try await scan.value
    // A subsequent use of this hash must look up its own indices.
    try await backend.setFilesWanted(torrentID: id, fileIndices: [0], wanted: false)
    #expect(transport.stats().fileListRequests == 2)
  }

  @Test("Cold-start login and mid-batch 403 rotation coalesce under concurrent file-list fetches")
  func loginCoalescingAnd403RotationCoalescing() async throws {
    final class SessionState: @unchecked Sendable {
      private let lock = NSLock()
      private var sessionNumber = 0
      private var currentSID = ""
      private var expireFirstSession = false

      func issueNewSession() -> String {
        lock.withLock {
          sessionNumber += 1
          currentSID = "sid-\(sessionNumber)"
          return currentSID
        }
      }

      func setExpireFirstSession(_ flag: Bool) {
        lock.withLock { expireFirstSession = flag }
      }

      func isAuthorized(cookieHeader: String?) -> Bool {
        lock.withLock {
          guard let cookieHeader, cookieHeader == "SID=\(currentSID)" else { return false }
          if expireFirstSession && sessionNumber == 1 {
            return false
          }
          return true
        }
      }
    }

    let state = SessionState()
    let ids = (0..<24).map { TorrentID(makeIssue176Hash(index: $0)) }

    let transport = DelayedQBitFileListTransport { request, hash in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        try await Task.sleep(for: .milliseconds(25))
        let sid = state.issueNewSession()
        return (
          Data("Ok.".utf8),
          try makeIssue176HTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=\(sid); Path=/"]
          )
        )
      }

      try await Task.sleep(for: .milliseconds(10))
      guard state.isAuthorized(cookieHeader: request.value(forHTTPHeaderField: "Cookie")) else {
        return (Data("Forbidden".utf8), try makeIssue176HTTPResponse(url: url, statusCode: 403))
      }

      let resolvedHash = try #require(hash)
      let json =
        #"[{"index":0,"name":"\#(resolvedHash)/file.bin","size":1024,"progress":1.0,"priority":1}]"#
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }

    let backend = QBittorrentBackend(
      profile: makeIssue176Profile(username: "admin", password: "secret"),
      transport: transport
    )

    // Cold-start batch: only 1 login across all concurrent requests.
    let firstMapped = try await backend.getTorrentFileLists(ids: ids)
    let afterFirst = transport.stats()
    #expect(firstMapped.count == 24)
    #expect(afterFirst.loginRequests == 1)
    #expect(afterFirst.peakFileListConcurrency >= 2)
    #expect(afterFirst.peakFileListConcurrency <= QBittorrentBackend.maxConcurrentFileListRequests)
    #expect(afterFirst.requestedCookiesForFileLists.allSatisfy { $0 == "SID=sid-1" })

    // Mid-batch 403 expiration: only 1 re-login rotation across concurrent 403s.
    state.setExpireFirstSession(true)
    let secondMapped = try await backend.getTorrentFileLists(ids: ids)
    let afterSecond = transport.stats()
    #expect(secondMapped.count == 24)
    #expect(afterSecond.loginRequests == 2)
    #expect(await backend.sessionSyncState.rotationCount == 1)
    #expect(await backend.activeSessionCookie?.value == "sid-2")
    #expect(afterSecond.peakFileListConcurrency <= QBittorrentBackend.maxConcurrentFileListRequests)
  }

  @Test("Empty file lists are preserved conservatively and HTTP/decoding failures abort promptly")
  func conservativeMissingDataAndFailureBehavior() async throws {
    let ids = (0..<32).map { TorrentID(makeIssue176Hash(index: $0)) }
    let emptyID = ids[3]

    // 1. Empty [] response is preserved per-ID so callers fail closed via canInspectFiles.
    let emptyTransport = DelayedQBitFileListTransport { request, hash in
      let url = try #require(request.url)
      try await Task.sleep(for: .milliseconds(5))
      let resolvedHash = try #require(hash)
      if resolvedHash == emptyID.rawValue {
        return (Data("[]".utf8), try makeIssue176HTTPResponse(url: url))
      }
      let json =
        #"[{"index":0,"name":"\#(resolvedHash)/f.mkv","size":512,"progress":1.0,"priority":1}]"#
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }
    let emptyBackend = QBittorrentBackend(
      profile: makeIssue176Profile(),
      transport: emptyTransport
    )
    let emptyMapped = try await emptyBackend.getTorrentFileLists(ids: ids)
    #expect(emptyMapped.count == ids.count)
    #expect(emptyMapped[emptyID] == [])
    #expect(PayloadCollisionDetector.canInspectFiles(emptyMapped[emptyID] ?? []) == false)

    // 2. HTTP 500 on one item fails fast, cancels in-flight siblings, and stops queueing.
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let failingHash = ids[2].rawValue
    let failingTransport = DelayedQBitFileListTransport(gated: true) { request, hash in
      let url = try #require(request.url)
      if hash == failingHash {
        return (Data("Server Error".utf8), try makeIssue176HTTPResponse(url: url, statusCode: 500))
      }
      try await Task.sleep(for: .seconds(5))
      return (Data("[]".utf8), try makeIssue176HTTPResponse(url: url))
    }
    let failingBackend = QBittorrentBackend(
      profile: makeIssue176Profile(),
      transport: failingTransport
    )
    let failingTask = Task {
      try await failingBackend.getTorrentFileLists(ids: ids)
    }
    await failingTransport.waitUntilFileListInFlight(reaches: cap)
    failingTransport.openGate()
    do {
      _ = try await failingTask.value
      Issue.record("Expected HTTP 500 error")
    } catch TransmissionRPCError.httpError(statusCode: 500, message: _) {
      // Expected
    }
    let failingStats = failingTransport.stats()
    #expect(failingStats.fileListRequests == cap)
    #expect(failingStats.cancelledFileListRequests == cap - 1)

    // 3. Malformed JSON throws decodingError, cancels in-flight siblings, and stops queueing.
    let decodeTransport = DelayedQBitFileListTransport(gated: true) { request, hash in
      let url = try #require(request.url)
      if hash == ids[1].rawValue {
        return (Data("{not-json".utf8), try makeIssue176HTTPResponse(url: url))
      }
      try await Task.sleep(for: .seconds(5))
      return (Data("[]".utf8), try makeIssue176HTTPResponse(url: url))
    }
    let decodeBackend = QBittorrentBackend(
      profile: makeIssue176Profile(),
      transport: decodeTransport
    )
    let decodeTask = Task {
      try await decodeBackend.getTorrentFileLists(ids: ids)
    }
    await decodeTransport.waitUntilFileListInFlight(reaches: cap)
    decodeTransport.openGate()
    do {
      _ = try await decodeTask.value
      Issue.record("Expected decodingError")
    } catch TransmissionRPCError.decodingError {
      // Expected
    }
    let decodeStats = decodeTransport.stats()
    #expect(decodeStats.fileListRequests == cap)
    #expect(decodeStats.cancelledFileListRequests == cap - 1)
  }

  @Test("Cancellation aborts in-flight file-list requests and prevents further dispatch")
  func cancellationAbortsInFlightAndStopsQueueing() async throws {
    let ids = (0..<48).map { TorrentID(makeIssue176Hash(index: $0)) }
    let cap = QBittorrentBackend.maxConcurrentFileListRequests

    let transport = DelayedQBitFileListTransport(gated: true) { request, _ in
      let url = try #require(request.url)
      return (Data("[]".utf8), try makeIssue176HTTPResponse(url: url))
    }
    let backend = QBittorrentBackend(
      profile: makeIssue176Profile(),
      transport: transport
    )

    let task = Task {
      try await backend.getTorrentFileLists(ids: ids)
    }

    await transport.waitUntilFileListInFlight(reaches: cap)
    #expect(transport.stats().peakFileListConcurrency == cap)

    task.cancel()

    do {
      _ = try await task.value
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // Expected
    }

    let stats = transport.stats()
    #expect(stats.fileListRequests == cap)
    #expect(stats.cancelledFileListRequests == cap)
    #expect(stats.peakFileListConcurrency == cap)
  }

  @Test("Profile switch and clearSession mid-flight abort with profileChanged and isolate hosts")
  func profileSwitchAndClearSessionBehavior() async throws {
    let ids = (0..<48).map { TorrentID(makeIssue176Hash(index: $0)) }
    let cap = QBittorrentBackend.maxConcurrentFileListRequests
    let profileA = makeIssue176Profile(host: "127.0.0.1", port: 8080)
    let profileB = makeIssue176Profile(host: "127.0.0.2", port: 8081)

    let transport = DelayedQBitFileListTransport(gated: true) { request, hash in
      let url = try #require(request.url)
      let resolvedHash = try #require(hash)
      let host = url.host ?? ""
      let json = """
        [{"index":0,"name":"\(host)/\(resolvedHash).mkv","size":4096,"progress":1.0,"priority":1}]
        """
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }
    let backend = QBittorrentBackend(profile: profileA, transport: transport)

    let switchTask = Task {
      try await backend.getTorrentFileLists(ids: ids)
    }
    await transport.waitUntilFileListInFlight(reaches: cap)

    await backend.updateProfile(profileB)
    transport.openGate()

    do {
      _ = try await switchTask.value
      Issue.record("Expected profileChanged on mid-flight profile switch")
    } catch TransmissionRPCError.profileChanged {
      // Expected
    }

    let afterSwitch = transport.stats()
    #expect(afterSwitch.fileListRequests == cap)
    #expect(afterSwitch.requestedHosts.allSatisfy { $0 == "127.0.0.1:8080" })

    // Subsequent call on Profile B succeeds cleanly against 127.0.0.2:8081.
    let bIDs = Array(ids.prefix(3))
    let bMapped = try await backend.getTorrentFileLists(ids: bIDs)
    #expect(bMapped.count == 3)
    for id in bIDs {
      #expect(bMapped[id]?.first?.name == "127.0.0.2/\(id.rawValue).mkv")
    }

    // clearSession() mid-flight also aborts with profileChanged and stops queueing.
    let clearTransport = DelayedQBitFileListTransport(gated: true) { request, _ in
      let url = try #require(request.url)
      let json = #"[{"index":0,"name":"file.mkv","size":1024,"progress":1.0,"priority":1}]"#
      return (Data(json.utf8), try makeIssue176HTTPResponse(url: url))
    }
    let clearBackend = QBittorrentBackend(profile: profileA, transport: clearTransport)
    let clearTask = Task {
      try await clearBackend.getTorrentFileLists(ids: ids)
    }
    await clearTransport.waitUntilFileListInFlight(reaches: cap)

    await clearBackend.clearSession()
    clearTransport.openGate()

    do {
      _ = try await clearTask.value
      Issue.record("Expected profileChanged on mid-flight clearSession")
    } catch TransmissionRPCError.profileChanged {
      // Expected
    }
    #expect(clearTransport.stats().fileListRequests == cap)

    // Authenticated clearSession() mid-flight must not retry HTTP 403 or re-authenticate.
    let authProfile = makeIssue176Profile(
      host: "127.0.0.1",
      port: 8080,
      username: "admin",
      password: "secret"
    )
    let authClearTransport = DelayedQBitFileListTransport(gated: true) { request, _ in
      let url = try #require(request.url)
      if url.path.hasSuffix("/auth/login") {
        return (
          Data("Ok.".utf8),
          try makeIssue176HTTPResponse(
            url: url,
            statusCode: 200,
            headers: ["Set-Cookie": "SID=sid-clear-1; Path=/"]
          )
        )
      }
      return (Data("Forbidden".utf8), try makeIssue176HTTPResponse(url: url, statusCode: 403))
    }
    let authClearBackend = QBittorrentBackend(
      profile: authProfile,
      transport: authClearTransport
    )
    let authClearTask = Task {
      try await authClearBackend.getTorrentFileLists(ids: ids)
    }
    await authClearTransport.waitUntilFileListInFlight(reaches: cap)

    await authClearBackend.clearSession()
    authClearTransport.openGate()

    do {
      _ = try await authClearTask.value
      Issue.record("Expected profileChanged on authenticated mid-flight clearSession + 403")
    } catch TransmissionRPCError.profileChanged {
      // Expected
    }
    let authClearStats = authClearTransport.stats()
    #expect(authClearStats.fileListRequests == cap)
    #expect(authClearStats.loginRequests == 1)
    #expect(await authClearBackend.sessionSyncState.rotationCount == 0)
  }
}
