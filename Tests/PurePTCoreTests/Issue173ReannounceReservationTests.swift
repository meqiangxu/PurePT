import Darwin
import Foundation
import Testing

@testable import PurePTCore

private final class GateSignal: @unchecked Sendable {
  private let lock = NSLock()
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var opened = false

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeNow: Bool = lock.withLock {
        if opened {
          return true
        }
        waiters.append(continuation)
        return false
      }
      if resumeNow {
        continuation.resume()
      }
    }
  }

  func open() {
    let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
      guard !opened else { return [] }
      opened = true
      let copy = waiters
      waiters.removeAll()
      return copy
    }
    for continuation in pending {
      continuation.resume()
    }
  }
}

private final class TestDateBox: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ initial: Date) {
    self.current = initial
  }

  var now: Date {
    lock.withLock { current }
  }

  func advance(by seconds: TimeInterval) {
    lock.withLock {
      current = current.addingTimeInterval(seconds)
    }
  }
}

private actor DelayedMockTorrentBackend: TorrentBackend {
  nonisolated let engineKind: EngineKind = .transmission
  private var profile: ServerProfile
  let torrents: [Torrent]
  private let releaseGate: GateSignal?
  private var reannounceBehavior: @Sendable ([TorrentID]) async throws -> Void
  private(set) var reannounceBatches: [[TorrentID]] = []

  init(
    profile: ServerProfile,
    torrents: [Torrent],
    releaseGate: GateSignal? = nil,
    reannounceBehavior: @escaping @Sendable ([TorrentID]) async throws -> Void = { _ in }
  ) {
    self.profile = profile
    self.torrents = torrents
    self.releaseGate = releaseGate
    self.reannounceBehavior = reannounceBehavior
  }

  var currentProfile: ServerProfile { profile }
  var currentProfileEpoch: UInt64 { 1 }
  var sessionSyncState: BackendSessionSyncState {
    BackendSessionSyncState(sessionID: "mock-session", rotationCount: 0)
  }

  func updateProfile(_ newProfile: ServerProfile) { profile = newProfile }
  func clearSession() {}

  func setReannounceBehavior(
    _ behavior: @escaping @Sendable ([TorrentID]) async throws -> Void
  ) {
    self.reannounceBehavior = behavior
  }

  func getSession() async throws -> SessionConfig { SessionConfig() }
  func getSession(timeout: TimeInterval) async throws -> SessionConfig { SessionConfig() }
  func setSession(_ updates: SessionUpdate) async throws {}
  func enforcePTSafeMode() async throws {}
  func getSessionStats() async throws -> SessionStats { SessionStats() }
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] { [] }
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    FleetPollTelemetry(stats: SessionStats(), summaries: [])
  }
  func portTest() async throws -> Bool { true }
  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    FreeSpaceResult(path: path, sizeBytes: 1_000_000_000)
  }
  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent] {
    guard let ids else { return torrents }
    let set = Set(ids)
    return torrents.filter { set.contains($0.id) }
  }
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse {
    TorrentDeltaResponse(torrents: torrents, removedIDs: [])
  }
  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    throw PurePTAutomationError.invalidArguments("Unused in test")
  }
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    throw PurePTAutomationError.invalidArguments("Unused in test")
  }
  func startTorrents(ids: [TorrentID]?) async throws {}
  func stopTorrents(ids: [TorrentID]?) async throws {}
  func verifyTorrents(ids: [TorrentID]) async throws {}
  func reannounceTorrents(ids: [TorrentID]) async throws {
    reannounceBatches.append(ids)
    if reannounceBatches.count == 1, let releaseGate {
      await releaseGate.wait()
    }
    try await reannounceBehavior(ids)
  }
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {}
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {}
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {}
}

private final class DelayedTransmissionMockServer: @unchecked Sendable {
  let port: Int
  let targetHash: String
  private let serverFD: Int32
  private let stateLock = NSLock()
  private let enteredReannounce = DispatchSemaphore(value: 0)
  private let releaseReannounce = DispatchSemaphore(value: 0)
  private let stopLock = NSLock()
  private var stopped = false
  private var acceptThread: Thread?
  private var reannounceBodies: [String] = []
  private var reannounceCountValue = 0
  private var releaseTimedOut = false

  var didTimeOutWaitingForRelease: Bool {
    stateLock.withLock { releaseTimedOut }
  }

  var reannounceCount: Int {
    stateLock.withLock { reannounceCountValue }
  }

  var capturedReannounceBodies: [String] {
    stateLock.withLock { reannounceBodies }
  }

  init(targetHash: String) throws {
    self.targetHash = targetHash
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var reuse: Int32 = 1
    _ = Darwin.setsockopt(
      fd,
      SOL_SOCKET,
      SO_REUSEADDR,
      &reuse,
      socklen_t(MemoryLayout<Int32>.size)
    )

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindStatus = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
        Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindStatus == 0 else {
      let code = Int(errno)
      _ = Darwin.close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: code)
    }

    guard Darwin.listen(fd, 16) == 0 else {
      let code = Int(errno)
      _ = Darwin.close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: code)
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameStatus = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
        Darwin.getsockname(fd, saPtr, &boundLen)
      }
    }
    guard nameStatus == 0 else {
      let code = Int(errno)
      _ = Darwin.close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: code)
    }

    self.serverFD = fd
    self.port = Int(UInt16(bigEndian: boundAddr.sin_port))
  }

  func start() {
    let thread = Thread { [weak self] in
      self?.acceptLoop()
    }
    self.acceptThread = thread
    thread.start()
  }

  func waitForReannounceStart(timeoutSeconds: TimeInterval = 5) -> Bool {
    enteredReannounce.wait(timeout: .now() + timeoutSeconds) == .success
  }

  func allowReannounceCompletion() {
    releaseReannounce.signal()
  }

  func stop() {
    let shouldClose = stopLock.withLock { () -> Bool in
      if stopped { return false }
      stopped = true
      return true
    }
    guard shouldClose else { return }
    releaseReannounce.signal()
    releaseReannounce.signal()
    _ = Darwin.shutdown(serverFD, SHUT_RDWR)
    _ = Darwin.close(serverFD)
  }

  private func acceptLoop() {
    while true {
      let isStopped = stopLock.withLock { stopped }
      if isStopped { return }

      var clientAddr = sockaddr_in()
      var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
          Darwin.accept(serverFD, saPtr, &clientLen)
        }
      }
      if clientFD < 0 {
        if errno == EINTR { continue }
        return
      }
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.handleClient(clientFD)
      }
    }
  }

  private func handleClient(_ fd: Int32) {
    defer { _ = Darwin.close(fd) }
    guard let request = Self.readHTTPRequest(from: fd) else { return }
    let bodyString = String(decoding: request.body, as: UTF8.self)
    let jsonObj = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
    let method = jsonObj?["method"] as? String ?? ""

    let responseJSON: String
    if method == "torrent-get" {
      responseJSON = """
        {"result":"success","arguments":{"torrents":[{
          "id":1,
          "hashString":"\(targetHash)",
          "name":"DelayedMockTorrent",
          "status":6,
          "error":1,
          "errorString":"Tracker temporary error",
          "totalSize":1024,
          "sizeWhenDone":1024,
          "leftUntilDone":0,
          "percentDone":1.0,
          "rateDownload":0,
          "rateUpload":0,
          "uploadRatio":1.0,
          "secondsSeeding":60,
          "eta":-1,
          "isPrivate":true,
          "labels":[],
          "trackerStats":[]
        }]}}
        """
    } else if method == "torrent-reannounce" {
      stateLock.withLock {
        reannounceCountValue += 1
        reannounceBodies.append(bodyString)
      }
      enteredReannounce.signal()
      if releaseReannounce.wait(timeout: .now() + 5) == .timedOut {
        stateLock.withLock { releaseTimedOut = true }
      }
      responseJSON = "{\"result\":\"success\",\"arguments\":{}}"
    } else {
      responseJSON = "{\"result\":\"success\",\"arguments\":{}}"
    }

    let responseData = Data(responseJSON.utf8)
    let header =
      "HTTP/1.1 200 OK\r\n"
      + "Content-Type: application/json\r\n"
      + "Content-Length: \(responseData.count)\r\n"
      + "Connection: close\r\n\r\n"
    var payload = Data(header.utf8)
    payload.append(responseData)
    Self.writeAll(payload, to: fd)
  }

  private static func readHTTPRequest(from fd: Int32) -> (headers: String, body: Data)? {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    var headerEndIndex: Int?
    var contentLength = 0
    let delimiter = Data("\r\n\r\n".utf8)

    while true {
      let count = chunk.withUnsafeMutableBytes { rawBuffer -> Int in
        guard let baseAddress = rawBuffer.baseAddress else { return 0 }
        return Darwin.read(fd, baseAddress, rawBuffer.count)
      }
      if count < 0 {
        if errno == EINTR { continue }
        return nil
      }
      if count == 0 {
        break
      }
      buffer.append(chunk, count: count)

      if headerEndIndex == nil, let range = buffer.range(of: delimiter) {
        headerEndIndex = range.upperBound
        let headerString = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
        for line in headerString.split(separator: "\r\n") {
          let lower = line.lowercased()
          if lower.hasPrefix("content-length:"),
            let rawLength = line.split(separator: ":", maxSplits: 1).last
          {
            contentLength = Int(rawLength.trimmingCharacters(in: .whitespaces)) ?? 0
          }
        }
      }

      if let end = headerEndIndex, buffer.count - end >= contentLength {
        let headers = String(decoding: buffer[..<end], as: UTF8.self)
        let body = buffer[end..<(end + contentLength)]
        return (headers, Data(body))
      }
    }
    return nil
  }

  private static func writeAll(_ data: Data, to fd: Int32) {
    data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return }
      var written = 0
      while written < rawBuffer.count {
        let result = Darwin.write(fd, baseAddress.advanced(by: written), rawBuffer.count - written)
        if result < 0 {
          if errno == EINTR { continue }
          return
        }
        if result == 0 {
          return
        }
        written += result
      }
    }
  }
}

@Suite("Issue #173 Reannounce Reservation")
struct Issue173ReannounceReservationTests {
  private static func makeTorrent(hash: String, name: String, hasError: Bool = true) -> Torrent {
    Torrent(
      id: TorrentID(hash),
      name: name,
      status: .seed,
      percentDone: 1.0,
      totalSize: 1024,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 1.0,
      uploadedEver: 1024,
      downloadedEver: 1024,
      eta: -1,
      error: hasError ? 1 : 0,
      errorString: hasError ? "Tracker error" : "",
      downloadDir: "/downloads",
      addedDate: 1_760_000_000,
      hashString: hash,
      isPrivate: true,
      sizeWhenDone: 1024,
      secondsSeeding: 120
    )
  }

  private static func makeTempDir(scope: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue173-\(scope)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    return dir
  }

  private static func makeStore(
    defaults: UserDefaults,
    profile: ServerProfile
  ) throws -> PurePTStore {
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)
    return store
  }

  @Test("Concurrent callers against delayed backend send one RPC and skip truncated IDs")
  func testConcurrentCallersDelayedBackendAndTruncatedBatch() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-delayed")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let h1 = String(repeating: "a", count: 40)
    let h2 = String(repeating: "b", count: 40)
    let profile = ServerProfile(name: "Tx", host: "127.0.0.1", port: 9091, engine: .transmission)
    let store = try Self.makeStore(defaults: defaults, profile: profile)
    let clock = TestDateBox(Date(timeIntervalSince1970: 1_760_000_000))
    let releaseFirstRPC = GateSignal()

    let backend = DelayedMockTorrentBackend(
      profile: profile,
      torrents: [
        Self.makeTorrent(hash: h1, name: "T1"),
        Self.makeTorrent(hash: h2, name: "T2"),
      ],
      releaseGate: releaseFirstRPC
    )
    let limiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 1,
      userDefaultsBox: UserDefaultsBox(defaults)
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend },
      rateLimiter: limiter,
      nowProvider: { clock.now }
    )

    // Caller 1 requests [h1, h2] with maxBatchSize == 1; only h1 is reserved and dispatched.
    let firstTask = Task {
      try await service.reannounce(torrentIDs: [h1, h2])
    }
    defer { releaseFirstRPC.open() }
    let deadline = ContinuousClock.now + .seconds(5)
    while await backend.reannounceBatches.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await backend.reannounceBatches.count == 1)

    // While Caller 1 is suspended inside the RPC, Caller 2 requests only h1.
    let secondResult = try await service.reannounce(torrentIDs: [h1])
    #expect(secondResult.reannouncedIDs.isEmpty)
    #expect(secondResult.skippedCooldown.map(\.torrentID) == [h1])
    #expect(secondResult.skippedCooldown.first?.retryAfterSeconds == 60)

    // Truncated ID h2 must NOT have been reserved or placed on cooldown.
    let h2Partition = await limiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1), TorrentID(h2)],
      now: clock.now
    )
    #expect(h2Partition.skipped.map(\.id) == [TorrentID(h1)])
    #expect(h2Partition.allowed == [TorrentID(h2)])

    releaseFirstRPC.open()
    let firstResult = try await firstTask.value
    #expect(firstResult.reannouncedIDs == [h1])
    #expect(firstResult.truncatedCount == 1)
    #expect(firstResult.skippedCooldown.isEmpty)

    let batches = await backend.reannounceBatches
    #expect(batches == [[TorrentID(h1)]])

    // Even after Caller 1 completes, unsent h2 remains eligible with no cooldown.
    let afterPartition = await limiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1), TorrentID(h2)],
      now: clock.now
    )
    #expect(afterPartition.skipped.map(\.id) == [TorrentID(h1)])
    #expect(afterPartition.allowed == [TorrentID(h2)])
  }

  @Test("Concurrent disjoint batches avoid starvation across shared in-memory defaults")
  func testConcurrentDisjointBatchesSharedDefaults() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-disjoint")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let h1 = String(repeating: "1", count: 40)
    let h2 = String(repeating: "2", count: 40)
    let profileID = UUID()
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    let limiterA = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 1,
      userDefaultsBox: UserDefaultsBox(defaults)
    )
    let limiterB = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 1,
      userDefaultsBox: UserDefaultsBox(defaults)
    )

    let results = try await withThrowingTaskGroup(
      of: ReannounceBatchReservation.self
    ) { group in
      group.addTask {
        try await limiterA.reserveBatch(
          profileID: profileID,
          torrentIDs: [TorrentID(h1), TorrentID(h2)],
          now: now
        )
      }
      group.addTask {
        try await limiterB.reserveBatch(
          profileID: profileID,
          torrentIDs: [TorrentID(h1), TorrentID(h2)],
          now: now
        )
      }
      group.addTask {
        try await limiterB.reserveBatch(
          profileID: profileID,
          torrentIDs: [TorrentID(h1), TorrentID(h2)],
          now: now
        )
      }
      var collected: [ReannounceBatchReservation] = []
      for try await item in group {
        collected.append(item)
      }
      return collected
    }

    let nonEmpty = results.filter { !$0.allowed.isEmpty }
    let empty = results.filter { $0.allowed.isEmpty }
    #expect(nonEmpty.count == 2)
    #expect(empty.count == 1)
    #expect(Set(nonEmpty.flatMap(\.allowed)) == Set([TorrentID(h1), TorrentID(h2)]))
    #expect(nonEmpty.flatMap(\.allowed).count == 2)
    #expect(empty.first?.skipped.map(\.id) == [TorrentID(h1), TorrentID(h2)])
  }

  @Test("Failure and cancellation release reservations without clobbering newer tokens")
  func testFailureCancellationAndStaleTokenSafety() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-release")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let h1 = String(repeating: "c", count: 40)
    let profile = ServerProfile(name: "Tx", host: "127.0.0.1", port: 9091, engine: .transmission)
    let store = try Self.makeStore(defaults: defaults, profile: profile)
    let clock = TestDateBox(Date(timeIntervalSince1970: 1_760_000_000))
    let backend = DelayedMockTorrentBackend(
      profile: profile,
      torrents: [Self.makeTorrent(hash: h1, name: "T1")],
      reannounceBehavior: { _ in
        throw URLError(.cannotConnectToHost)
      }
    )
    let limiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      userDefaultsBox: UserDefaultsBox(defaults),
      reservationTimeoutSeconds: 10
    )
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in backend },
      rateLimiter: limiter,
      nowProvider: { clock.now }
    )

    // 1. RPC failure releases the reservation so retry succeeds immediately.
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.reannounce(torrentIDs: [h1])
    }
    await backend.setReannounceBehavior { _ in }
    let retryAfterFailure = try await service.reannounce(torrentIDs: [h1])
    #expect(retryAfterFailure.reannouncedIDs == [h1])
    #expect(retryAfterFailure.skippedCooldown.isEmpty)

    // 2. In-flight CancellationError releases the reservation.
    clock.advance(by: 65)
    await backend.setReannounceBehavior { _ in throw CancellationError() }
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await service.reannounce(torrentIDs: [h1])
    }
    let afterCancel = await limiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clock.now
    )
    #expect(afterCancel.allowed == [TorrentID(h1)])

    // 3. Stale token release/commit cannot clear a newer caller's active reservation.
    let tempDir = try Self.makeTempDir(scope: "stale-token")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let stateURL = tempDir.appendingPathComponent("stale.json")
    let fileLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      stateFileURL: stateURL,
      reservationTimeoutSeconds: 10
    )

    let staleRes = try await fileLimiter.reserveBatch(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clock.now
    )
    #expect(staleRes.allowed == [TorrentID(h1)])

    clock.advance(by: 12)  // Exceeds reservationTimeoutSeconds == 10
    let freshRes = try await fileLimiter.reserveBatch(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clock.now
    )
    #expect(freshRes.allowed == [TorrentID(h1)])
    #expect(freshRes.token != staleRes.token)

    await fileLimiter.releaseReservation(staleRes, now: clock.now)
    let stillReserved = await fileLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clock.now
    )
    #expect(stillReserved.allowed.isEmpty)
    #expect(stillReserved.skipped.map(\.id) == [TorrentID(h1)])

    // Stale commit must preserve freshRes's reservation token in persisted state.
    await fileLimiter.commitReservation(staleRes, now: clock.now)
    let rawAfterStaleCommit = try Data(contentsOf: stateURL)
    let decodedAfterStaleCommit = try #require(
      JSONSerialization.jsonObject(with: rawAfterStaleCommit) as? [String: Any]
    )
    let reservationsMap = try #require(
      decodedAfterStaleCommit["reservations"] as? [String: [String: Any]]
    )
    let storageKey = "\(profile.id.uuidString):\(h1)"
    #expect(reservationsMap[storageKey]?["token"] as? String == freshRes.token.uuidString)

    // Committing freshRes clears the reservation and keeps confirmed cooldown active.
    await fileLimiter.commitReservation(freshRes, now: clock.now)
    let confirmed = await fileLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clock.now.addingTimeInterval(20)
    )
    #expect(confirmed.allowed.isEmpty)
    #expect(confirmed.skipped.map(\.id) == [TorrentID(h1)])
  }

  @Test("Abandoned reservations recover on dead PID, expiration, clock skew, and corrupt JSON")
  func testAbandonedReservationsAndFileHardening() async throws {
    let tempDir = try Self.makeTempDir(scope: "abandoned")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let stateURL = tempDir.appendingPathComponent("reannounce.json")
    let profileID = UUID()
    let h1 = String(repeating: "d", count: 40)
    let storageKey = "\(profileID.uuidString):\(h1)"
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    // Spawn and reap /usr/bin/true on macOS to verify dead-PID recovery.
    #if os(macOS)
      let deadProc = Process()
      deadProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
      try deadProc.run()
      deadProc.waitUntilExit()
      let deadPID = deadProc.processIdentifier

      let deadPayload: [String: Any] = [
        "schemaVersion": 1,
        "confirmed": [:] as [String: Double],
        "reservations": [
          storageKey: [
            "token": UUID().uuidString,
            "reservedAt": now.timeIntervalSince1970,
            "expiresAt": now.addingTimeInterval(60).timeIntervalSince1970,
            "ownerPID": deadPID,
          ] as [String: Any]
        ],
      ]
      let deadData = try JSONSerialization.data(withJSONObject: deadPayload)
      try deadData.write(to: stateURL)
    #endif

    let limiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      stateFileURL: stateURL,
      reservationTimeoutSeconds: 60
    )

    #if os(macOS)
      let reclaimed = try await limiter.reserveBatch(
        profileID: profileID,
        torrentIDs: [TorrentID(h1)],
        now: now
      )
      #expect(reclaimed.allowed == [TorrentID(h1)])
      await limiter.releaseReservation(reclaimed, now: now)
    #endif

    // Future clock skew reservation is pruned.
    let skewPayload: [String: Any] = [
      "schemaVersion": 1,
      "confirmed": [:] as [String: Double],
      "reservations": [
        storageKey: [
          "token": UUID().uuidString,
          "reservedAt": now.addingTimeInterval(120).timeIntervalSince1970,
          "expiresAt": now.addingTimeInterval(180).timeIntervalSince1970,
          "ownerPID": Darwin.getpid(),
        ] as [String: Any]
      ],
    ]
    try JSONSerialization.data(withJSONObject: skewPayload).write(to: stateURL)
    let afterSkew = await limiter.partitionAllowed(
      profileID: profileID,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(afterSkew.allowed == [TorrentID(h1)])

    // Corrupt / wrong-schema state file is discarded and rewritten cleanly.
    try Data("{\"schemaVersion\":99,\"bad\":true}".utf8).write(to: stateURL)
    let afterCorrupt = try await limiter.reserveBatch(
      profileID: profileID,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(afterCorrupt.allowed == [TorrentID(h1)])
    await limiter.releaseReservation(afterCorrupt, now: now)
    #expect(!FileManager.default.fileExists(atPath: stateURL.path))

    // Symlink target must never be read or overwritten.
    let targetURL = tempDir.appendingPathComponent("secret-target.txt")
    let sentinel = "do-not-modify"
    try Data(sentinel.utf8).write(to: targetURL)
    try FileManager.default.createSymbolicLink(at: stateURL, withDestinationURL: targetURL)

    let afterSymlink = try await limiter.reserveBatch(
      profileID: profileID,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(afterSymlink.allowed == [TorrentID(h1)])
    await limiter.releaseReservation(afterSymlink, now: now)
    let targetContent = try String(contentsOf: targetURL, encoding: .utf8)
    #expect(targetContent == sentinel)

    // FIFO (named pipe) at stateFileURL must not block while holding flock.
    let fifoStatus = stateURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
      guard let ptr else { return -1 }
      return Darwin.mkfifo(ptr, mode_t(0o600))
    }
    #expect(fifoStatus == 0)
    let afterFIFO = try await limiter.reserveBatch(
      profileID: profileID,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(afterFIFO.allowed == [TorrentID(h1)])
    await limiter.releaseReservation(afterFIFO, now: now)
  }

  @Test("Readers respect the reserving caller's expiry, even with a shorter or disabled limit")
  func testSharedReservationExpiry() async throws {
    let dir = try Self.makeTempDir(scope: "mixed-timeouts")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let profile = UUID()
    let id = TorrentID("a")
    let now = Date()
    let owner = ReannounceRateLimiter(stateFileURL: url)
    let reservation = try await owner.reserveBatch(profileID: profile, torrentIDs: [id], now: now)
    #expect(reservation.allowed == [id])

    let later = now.addingTimeInterval(2)
    for cooldown in [60.0, 0.0] {
      let reader = ReannounceRateLimiter(
        cooldownSeconds: cooldown, stateFileURL: url, reservationTimeoutSeconds: 1
      )
      _ = await reader.partitionAllowed(
        profileID: profile, torrentIDs: [TorrentID("b")], now: later)
      let check = await owner.partitionAllowed(profileID: profile, torrentIDs: [id], now: later)
      #expect(check.skipped.map(\.id) == [id])
    }
  }

  @Test("Stale defaults cannot erase an active in-process confirmation")
  func testStaleDefaultsPreserveLocalCooldown() async throws {
    let (defaults, suite) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-stale")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let box = UserDefaultsBox(defaults)
    let limiter = ReannounceRateLimiter(userDefaultsBox: box)
    let profile = UUID()
    let ids = [TorrentID("a"), TorrentID("b")]
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    await limiter.recordReannounce(profileID: profile, torrentIDs: [ids[0]], now: now)
    defaults.set(
      ["\(profile.uuidString):b": now.timeIntervalSince1970],
      forKey: AppPersistenceKeys.reannounceCooldowns
    )

    for reader in [limiter, ReannounceRateLimiter(userDefaultsBox: box)] {
      let check = await reader.partitionAllowed(
        profileID: profile, torrentIDs: ids, now: now.addingTimeInterval(1)
      )
      #expect(check.skipped.map(\.id) == ids)
    }
    let expired = await limiter.partitionAllowed(
      profileID: profile, torrentIDs: ids, now: now.addingTimeInterval(60)
    )
    #expect(expired.allowed == ids)
  }

  @Test("A shorter cooldown cannot delete another helper's confirmed timestamp")
  func testSharedConfirmedRetention() async throws {
    let dir = try Self.makeTempDir(scope: "retention")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (defaults, suite) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-retention")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let profile = UUID()
    let id = TorrentID("a")
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    for url in [dir.appendingPathComponent("state.json"), nil] {
      let box = url == nil ? UserDefaultsBox(defaults) : nil
      let owner = ReannounceRateLimiter(
        cooldownSeconds: 120, userDefaultsBox: box, stateFileURL: url
      )
      let reservation = try await owner.reserveBatch(profileID: profile, torrentIDs: [id], now: now)
      await owner.commitReservation(reservation, now: now)
      let short = ReannounceRateLimiter(cooldownSeconds: 1, userDefaultsBox: box, stateFileURL: url)
      let later = now.addingTimeInterval(65)
      let eligible = await short.partitionAllowed(profileID: profile, torrentIDs: [id], now: later)
      #expect(eligible.allowed == [id])
      let fresh = ReannounceRateLimiter(
        cooldownSeconds: 120, userDefaultsBox: box, stateFileURL: url
      )
      let check = await fresh.partitionAllowed(profileID: profile, torrentIDs: [id], now: later)
      #expect(check.skipped.first?.retryAfterSeconds == 55)
    }
  }

  @Test("An unpersisted commit is recovered once the lock is available")
  func testCommitLockRecovery() async throws {
    let dir = try Self.makeTempDir(scope: "commit-recovery")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let limiter = ReannounceRateLimiter(stateFileURL: url, reservationTimeoutSeconds: 10)
    let profile = UUID()
    let id = TorrentID("a")
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let reservation = try await limiter.reserveBatch(profileID: profile, torrentIDs: [id], now: now)
    let lockPath = url.appendingPathExtension("lock").path
    let fd = Darwin.open(lockPath, O_RDWR | O_EXLOCK | O_NONBLOCK)
    try #require(fd >= 0)
    await limiter.commitReservation(reservation, now: now)
    _ = Darwin.close(fd)

    let later = now.addingTimeInterval(11)
    for reader in [limiter, ReannounceRateLimiter(stateFileURL: url)] {
      let check = try await reader.reserveBatch(profileID: profile, torrentIDs: [id], now: later)
      #expect(check.allowed.isEmpty)
      #expect(check.skipped.first?.retryAfterSeconds == 49)
    }
  }

  @Test("A release blocked by another lock holder is retried without clearing newer tokens")
  func testReleaseLockRecovery() async throws {
    let dir = try Self.makeTempDir(scope: "release-recovery")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let limiter = ReannounceRateLimiter(stateFileURL: url)
    let profile = UUID()
    let ids = [TorrentID("a"), TorrentID("b")]
    let now = Date()
    let batch = try await limiter.reserveBatch(profileID: profile, torrentIDs: ids, now: now)
    let fd = Darwin.open(url.appendingPathExtension("lock").path, O_RDWR | O_EXLOCK | O_NONBLOCK)
    try #require(fd >= 0)
    await limiter.releaseReservation(batch, now: now)
    _ = Darwin.close(fd)

    // Another helper finishes just the second ID and reserves it again before recovery.
    let other = ReannounceRateLimiter(stateFileURL: url)
    let partial = ReannounceBatchReservation(
      token: batch.token, profileID: profile, allowed: [ids[1]], skipped: [], truncatedCount: 0
    )
    await other.releaseReservation(partial, now: now)
    let newer = try await other.reserveBatch(profileID: profile, torrentIDs: [ids[1]], now: now)
    #expect(newer.allowed == [ids[1]])
    let retry = try await limiter.reserveBatch(profileID: profile, torrentIDs: ids, now: now)
    #expect(retry.allowed == [ids[0]])
    #expect(retry.skipped.map(\.id) == [ids[1]])
  }

  @Test("Observing a longer cooldown persists it even if the whole batch is skipped")
  func testLongerReaderRetention() async throws {
    let dir = try Self.makeTempDir(scope: "longer-reader")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let short = ReannounceRateLimiter(cooldownSeconds: 10, stateFileURL: url)
    let profile = UUID()
    let ids = [TorrentID("a")]
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    await short.recordReannounce(profileID: profile, torrentIDs: ids, now: now)
    for offset in [5, 11] {
      let later = now.addingTimeInterval(Double(offset))
      if offset == 11 {
        _ = await short.partitionAllowed(profileID: profile, torrentIDs: ids, now: later)
      }
      let reader = ReannounceRateLimiter(cooldownSeconds: 120, stateFileURL: url)
      let result = try await reader.reserveBatch(profileID: profile, torrentIDs: ids, now: later)
      #expect(result.skipped.first?.retryAfterSeconds == 120 - offset)
    }
  }

  @Test("Recording a success without a token preserves another caller's reservation")
  func testRecordPreservesReservation() async throws {
    let dir = try Self.makeTempDir(scope: "record-reserved")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let owner = ReannounceRateLimiter(stateFileURL: url)
    let other = ReannounceRateLimiter(cooldownSeconds: 1, stateFileURL: url)
    let profile = UUID()
    let ids = [TorrentID("a")]
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    _ = try await owner.reserveBatch(profileID: profile, torrentIDs: ids, now: now)
    await other.recordReannounce(profileID: profile, torrentIDs: ids, now: now)
    let retry = try await other.reserveBatch(
      profileID: profile, torrentIDs: ids, now: now.addingTimeInterval(2)
    )
    #expect(retry.skipped.first?.retryAfterSeconds == 58)
  }

  @Test("Oversized reservations fail without replacing another caller's state")
  func testOversizedReservation() async throws {
    let dir = try Self.makeTempDir(scope: "oversized")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("state.json")
    let limiter = ReannounceRateLimiter(maxBatchSize: 25_000, stateFileURL: url)
    let profile = UUID()
    let now = Date()
    _ = try await limiter.reserveBatch(profileID: profile, torrentIDs: [TorrentID("a")], now: now)
    let original = try Data(contentsOf: url)
    let ids = (0..<25_000).map { TorrentID(String(format: "%040x", $0)) }
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await limiter.reserveBatch(profileID: profile, torrentIDs: ids, now: now)
    }
    let unchanged = try Data(contentsOf: url) == original
    #expect(unchanged)
  }

  #if os(macOS)
    @Test("Cross-process flock serializes reservations and respects live child PIDs")
    func testCrossProcessFlockAndLivePIDReservation() async throws {
      let pythonURL = URL(fileURLWithPath: "/usr/bin/python3")
      guard FileManager.default.isExecutableFile(atPath: pythonURL.path) else {
        Issue.record("/usr/bin/python3 is required for flock verification")
        return
      }

      let tempDir = try Self.makeTempDir(scope: "flock")
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let stateURL = tempDir.appendingPathComponent("shared.json")
      let lockURL = stateURL.appendingPathExtension("lock")
      let readyURL = tempDir.appendingPathComponent("ready")
      let releaseURL = tempDir.appendingPathComponent("release")
      let exitURL = tempDir.appendingPathComponent("exit")

      let profileID = UUID()
      let h1 = String(repeating: "e", count: 40)
      let storageKey = "\(profileID.uuidString):\(h1)"
      let now = Date()

      let script = """
        import fcntl, json, os, sys, time, uuid
        state_path, lock_path, ready_path, release_path, exit_path, key, ts_s = sys.argv[1:8]
        ts = float(ts_s)
        lock_fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        payload = {
          "schemaVersion": 1,
          "confirmed": {},
          "reservations": {
            key: {
              "token": str(uuid.uuid4()),
              "reservedAt": ts,
              "expiresAt": ts + 300.0,
              "ownerPID": os.getpid(),
            }
          },
        }
        with open(state_path, "w") as f:
          json.dump(payload, f)
        with open(ready_path, "w") as f:
          f.write("ready")
        deadline = time.monotonic() + 120
        while not os.path.exists(release_path) and time.monotonic() < deadline:
          time.sleep(0.02)
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)
        exit_deadline = time.monotonic() + 120
        while not os.path.exists(exit_path) and time.monotonic() < exit_deadline:
          time.sleep(0.02)
        """

      let child = Process()
      child.executableURL = pythonURL
      child.arguments = [
        "-c",
        script,
        stateURL.path,
        lockURL.path,
        readyURL.path,
        releaseURL.path,
        exitURL.path,
        storageKey,
        String(now.timeIntervalSince1970),
      ]
      try child.run()
      defer {
        if child.isRunning {
          child.terminate()
          child.waitUntilExit()
        }
      }

      let deadline = Date().addingTimeInterval(30)
      while !FileManager.default.fileExists(atPath: readyURL.path) && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(FileManager.default.fileExists(atPath: readyURL.path))

      let acquiredTimeBox = TestDateBox(Date(timeIntervalSince1970: 0))
      let taskEntered = GateSignal()
      let limiter = ReannounceRateLimiter(
        cooldownSeconds: 300,
        maxBatchSize: 10,
        stateFileURL: stateURL,
        nowProvider: {
          let ts = Date()
          acquiredTimeBox.advance(by: ts.timeIntervalSince1970)
          return ts
        }
      )
      // A stalled holder must fail closed without waiting indefinitely or reading the clock.
      await #expect(throws: PurePTAutomationError.self) {
        _ = try await limiter.reserveBatch(profileID: profileID, torrentIDs: [TorrentID(h1)])
      }
      #expect(acquiredTimeBox.now.timeIntervalSince1970 == 0)

      let reserveTask = Task {
        taskEntered.open()
        return try await limiter.reserveBatch(
          profileID: profileID,
          torrentIDs: [TorrentID(h1)]
        )
      }

      await taskEntered.wait()
      // Give reserveTask a brief window to contend on flock before releasing, then assert
      // deterministically via the inside-lock nowProvider timestamp that flock blocked acquisition.
      try await Task.sleep(for: .milliseconds(100))
      #expect(acquiredTimeBox.now.timeIntervalSince1970 == 0)

      // Unlock flock while child PID is still alive: reserveBatch unblocks and skips h1.
      let releasedAt = Date()
      try Data("go".utf8).write(to: releaseURL)
      let whileAlive = try await reserveTask.value
      #expect(acquiredTimeBox.now >= releasedAt)
      #expect(whileAlive.allowed.isEmpty)
      #expect(whileAlive.skipped.map(\.id) == [TorrentID(h1)])

      // Once child exits, its abandoned reservation is reclaimed immediately.
      try Data("bye".utf8).write(to: exitURL)
      child.waitUntilExit()
      let afterExit = try await limiter.reserveBatch(
        profileID: profileID,
        torrentIDs: [TorrentID(h1)]
      )
      #expect(afterExit.allowed == [TorrentID(h1)])
    }
  #endif

  @Test("Fail-closed on lock/state IO errors, post-reserve cancel, and skewed defaults merge")
  func testFailClosedErrorsPostReserveCancelAndSkewedDefaults() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue173-hardening")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }

    let tempDir = try Self.makeTempDir(scope: "fail-closed")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let h1 = String(repeating: "7", count: 40)
    let profile = ServerProfile(name: "Tx", host: "127.0.0.1", port: 9091, engine: .transmission)
    let store = try Self.makeStore(defaults: defaults, profile: profile)
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Future-skewed UserDefaults entry must NOT wipe a valid confirmed cooldown in state file.
    let mergeStateURL = tempDir.appendingPathComponent("merge.json")
    let mergeLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      userDefaultsBox: UserDefaultsBox(defaults),
      stateFileURL: mergeStateURL
    )
    let validRes = try await mergeLimiter.reserveBatch(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    await mergeLimiter.commitReservation(validRes, now: now)
    defaults.set(
      ["\(profile.id.uuidString):\(h1)": 1e20],
      forKey: AppPersistenceKeys.reannounceCooldowns
    )
    let stillOnCooldown = await mergeLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: now.addingTimeInterval(10)
    )
    #expect(stillOnCooldown.allowed.isEmpty)
    #expect(stillOnCooldown.skipped.map(\.id) == [TorrentID(h1)])
    let cleanedDefaults = try #require(
      defaults.dictionary(forKey: AppPersistenceKeys.reannounceCooldowns)
    )
    let restoredTS = try #require(
      cleanedDefaults["\(profile.id.uuidString):\(h1)"] as? Double
    )
    #expect(abs(restoredTS - now.timeIntervalSince1970) < 0.001)

    // The reverse conflict must also preserve the valid timestamp and repair the file.
    let skewedFile: [String: Any] = [
      "schemaVersion": 1,
      "confirmed": ["\(profile.id.uuidString):\(h1)": now.timeIntervalSince1970 + 120],
      "reservations": [:] as [String: Any],
    ]
    try JSONSerialization.data(withJSONObject: skewedFile).write(to: mergeStateURL)
    let fromDefaults = await mergeLimiter.partitionAllowed(
      profileID: profile.id, torrentIDs: [TorrentID(h1)], now: now.addingTimeInterval(10)
    )
    #expect(fromDefaults.skipped.map(\.id) == [TorrentID(h1)])
    let fileOnly = ReannounceRateLimiter(stateFileURL: mergeStateURL)
    let repaired = await fileOnly.partitionAllowed(
      profileID: profile.id, torrentIDs: [TorrentID(h1)], now: now.addingTimeInterval(10)
    )
    #expect(repaired.skipped.map(\.id) == [TorrentID(h1)])

    // 2. Symlinked lock file fails closed without dispatching RPC.
    let symlinkStateURL = tempDir.appendingPathComponent("sym-state.json")
    let symlinkLockURL = symlinkStateURL.appendingPathExtension("lock")
    let lockTargetURL = tempDir.appendingPathComponent("lock-target.txt")
    try Data("x".utf8).write(to: lockTargetURL)
    try FileManager.default.createSymbolicLink(
      at: symlinkLockURL, withDestinationURL: lockTargetURL)

    let symBackend = DelayedMockTorrentBackend(
      profile: profile,
      torrents: [Self.makeTorrent(hash: h1, name: "T1")]
    )
    let symLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      stateFileURL: symlinkStateURL
    )
    let symService = PurePTAutomationService(
      store: store,
      backendFactory: { _ in symBackend },
      rateLimiter: symLimiter,
      nowProvider: { now }
    )
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await symService.reannounce(torrentIDs: [h1])
    }
    let symBatches = await symBackend.reannounceBatches
    #expect(symBatches.isEmpty)
    let symPartition = await symLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(symPartition.allowed.isEmpty)

    // 3. Unwritable state path (directory at stateFileURL) fails closed without dispatching RPC.
    let dirStateURL = tempDir.appendingPathComponent("dir-state.json", isDirectory: true)
    try FileManager.default.createDirectory(at: dirStateURL, withIntermediateDirectories: true)
    let dirLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      stateFileURL: dirStateURL
    )
    let dirService = PurePTAutomationService(
      store: store,
      backendFactory: { _ in symBackend },
      rateLimiter: dirLimiter,
      nowProvider: { now }
    )
    await #expect(throws: PurePTAutomationError.self) {
      _ = try await dirService.reannounce(torrentIDs: [h1])
    }
    #expect((await symBackend.reannounceBatches).isEmpty)
    let dirPartition = await dirLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(dirPartition.allowed.isEmpty)
    #expect(dirPartition.skipped.map(\.id) == [TorrentID(h1)])

    // 4. Unreadable state file (chmod 000) fails closed when running non-root.
    if Darwin.geteuid() != 0 {
      let unreadableStateURL = tempDir.appendingPathComponent("unreadable.json")
      try Data("{}".utf8).write(to: unreadableStateURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o000],
        ofItemAtPath: unreadableStateURL.path
      )
      defer {
        try? FileManager.default.setAttributes(
          [.posixPermissions: 0o600],
          ofItemAtPath: unreadableStateURL.path
        )
      }
      let unreadableLimiter = ReannounceRateLimiter(
        cooldownSeconds: 60,
        maxBatchSize: 10,
        stateFileURL: unreadableStateURL
      )
      await #expect(throws: PurePTAutomationError.self) {
        _ = try await unreadableLimiter.reserveBatch(
          profileID: profile.id,
          torrentIDs: [TorrentID(h1)],
          now: now
        )
      }
    }

    // 5. Post-reservation Task.isCancelled releases reservation and throws CancellationError.
    // Cancel the task synchronously inside `nowProvider`, which runs inside `reserveBatch`
    // strictly after `try Task.checkCancellation()` has passed and the lock is held.
    let cancelStateURL = tempDir.appendingPathComponent("cancel.json")
    let cancelBackend = DelayedMockTorrentBackend(
      profile: profile,
      torrents: [Self.makeTorrent(hash: h1, name: "T1")]
    )
    let cancelLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      stateFileURL: cancelStateURL
    )
    final class CancelHookBox: @unchecked Sendable {
      private let lock = NSLock()
      private var task: Task<RedactedReannounceResult, Error>?
      private var fired = false
      func setTask(_ value: Task<RedactedReannounceResult, Error>) {
        lock.withLock { task = value }
      }
      func cancelOnce() -> Bool {
        let target: Task<RedactedReannounceResult, Error>? = lock.withLock {
          guard !fired else { return nil }
          fired = true
          return task
        }
        target?.cancel()
        return target != nil
      }
    }
    let cancelHook = CancelHookBox()
    let cancelService = PurePTAutomationService(
      store: store,
      backendFactory: { _ in cancelBackend },
      rateLimiter: cancelLimiter,
      nowProvider: {
        _ = cancelHook.cancelOnce()
        return now
      }
    )
    let taskReady = GateSignal()
    let cancelledTask = Task {
      await taskReady.wait()
      return try await cancelService.reannounce(torrentIDs: [h1])
    }
    cancelHook.setTask(cancelledTask)
    taskReady.open()

    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }
    #expect((await cancelBackend.reannounceBatches).isEmpty)
    let afterPostCancel = await cancelLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: now
    )
    #expect(afterPostCancel.allowed == [TorrentID(h1)])

    // 6. Stale pre-lock timestamp cannot wipe a newer caller's active reservation/cooldown.
    let skewRaceURL = tempDir.appendingPathComponent("skew-race.json")
    let clockT = Date(timeIntervalSince1970: 1_760_000_000)
    let skewRaceLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      userDefaultsBox: UserDefaultsBox(defaults),
      stateFileURL: skewRaceURL
    )
    // Newer caller commits a confirmed cooldown at T + 10s.
    let newerRes = try await skewRaceLimiter.reserveBatch(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)],
      now: clockT.addingTimeInterval(10)
    )
    await skewRaceLimiter.commitReservation(newerRes, now: clockT.addingTimeInterval(10))
    // Delayed caller evaluates `now` inside the lock (nil -> nowProvider = T + 10s).
    let dynamicLimiter = ReannounceRateLimiter(
      cooldownSeconds: 60,
      maxBatchSize: 10,
      userDefaultsBox: UserDefaultsBox(defaults),
      stateFileURL: skewRaceURL,
      nowProvider: { clockT.addingTimeInterval(10) }
    )
    let stillProtected = await dynamicLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: [TorrentID(h1)]
    )
    #expect(stillProtected.allowed.isEmpty)
    #expect(stillProtected.skipped.map(\.id) == [TorrentID(h1)])
  }

  #if os(macOS)
    @Test("Two purept CLI processes racing on delayed RPC send exactly one reannounce")
    func testTwoPurePTCLIProcessesConcurrentReannounce() async throws {
      let env = ProcessInfo.processInfo.environment
      let requireCLI = env["PUREPT_REQUIRE_CLI_E2E"] == "1"
      guard let cliPath = env["PUREPT_CLI_BIN"], !cliPath.isEmpty else {
        if requireCLI {
          Issue.record("PUREPT_CLI_BIN must be set when PUREPT_REQUIRE_CLI_E2E=1")
        }
        return
      }
      guard FileManager.default.isExecutableFile(atPath: cliPath) else {
        Issue.record("PUREPT_CLI_BIN is not executable: \(cliPath)")
        return
      }

      let h1 = String(repeating: "f", count: 40)
      let server = try DelayedTransmissionMockServer(targetHash: h1)
      server.start()
      defer { server.stop() }

      let prefix = env["PUREPT_TEST_DEFAULTS_PREFIX"] ?? "com.purept.tests.issue173"
      let suiteName = "\(prefix).issue173.\(UUID().uuidString)"
      let stateURL = ReannounceRateLimiter.defaultStateFileURL(suiteName: suiteName)
      let lockURL = stateURL.appendingPathExtension("lock")
      let prefsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Preferences/\(suiteName).plist")

      guard let defaults = UserDefaults(suiteName: suiteName) else {
        Issue.record("Could not create isolated UserDefaults suite \(suiteName)")
        return
      }
      defer {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: prefsURL)
        try? FileManager.default.removeItem(at: stateURL)
        try? FileManager.default.removeItem(at: lockURL)
      }

      let profile = ServerProfile(
        name: "CLI-Race",
        host: "127.0.0.1",
        port: server.port,
        rpcPath: "/transmission/rpc",
        engine: .transmission
      )
      let encodedProfiles = try JSONEncoder().encode([profile])
      defaults.set(encodedProfiles, forKey: AppPersistenceKeys.profiles)
      defaults.set(profile.id.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
      defaults.synchronize()

      func launchCLI() throws -> (process: Process, stdoutPipe: Pipe, stderrPipe: Pipe) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cliPath)
        proc.arguments = ["reannounce", h1, "--json"]
        var childEnv = ProcessInfo.processInfo.environment
        childEnv[PurePTStore.defaultsSuiteEnvKey] = suiteName
        proc.environment = childEnv
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        return (proc, outPipe, errPipe)
      }

      let first = try launchCLI()
      defer {
        if first.process.isRunning {
          first.process.terminate()
          first.process.waitUntilExit()
        }
      }

      try #require(server.waitForReannounceStart(timeoutSeconds: 30))

      // Launch second CLI process while first process is still suspended in torrent-reannounce.
      let second = try launchCLI()
      defer {
        if second.process.isRunning {
          second.process.terminate()
          second.process.waitUntilExit()
        }
      }

      let secondData = try second.stdoutPipe.fileHandleForReading.readToEnd() ?? Data()
      let secondErrData = try second.stderrPipe.fileHandleForReading.readToEnd() ?? Data()
      second.process.waitUntilExit()
      if second.process.terminationStatus != 0 {
        Issue.record(
          "Second CLI failed: \(String(decoding: secondErrData, as: UTF8.self))"
        )
      }
      #expect(second.process.terminationStatus == 0)

      let secondResult = try JSONDecoder().decode(RedactedReannounceResult.self, from: secondData)
      #expect(secondResult.reannouncedIDs.isEmpty)
      #expect(secondResult.skippedCooldown.map(\.torrentID) == [h1])
      #expect((secondResult.skippedCooldown.first?.retryAfterSeconds ?? 0) > 0)

      // Only now release the first CLI process's delayed RPC.
      server.allowReannounceCompletion()
      let firstData = try first.stdoutPipe.fileHandleForReading.readToEnd() ?? Data()
      let firstErrData = try first.stderrPipe.fileHandleForReading.readToEnd() ?? Data()
      first.process.waitUntilExit()
      if first.process.terminationStatus != 0 {
        Issue.record(
          "First CLI failed: \(String(decoding: firstErrData, as: UTF8.self))"
        )
      }
      #expect(first.process.terminationStatus == 0)

      let firstResult = try JSONDecoder().decode(RedactedReannounceResult.self, from: firstData)
      #expect(firstResult.reannouncedIDs == [h1])
      #expect(firstResult.skippedCooldown.isEmpty)

      #expect(!server.didTimeOutWaitingForRelease)
      #expect(server.reannounceCount == 1)
      #expect(server.capturedReannounceBodies.count == 1)
    }
  #endif
}
