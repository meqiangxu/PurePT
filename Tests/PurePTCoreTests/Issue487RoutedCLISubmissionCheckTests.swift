import Foundation
import PurePTCore
import Testing

private struct AsyncGate: Sendable {
  let enteredStream: AsyncStream<Void>
  let enteredContinuation: AsyncStream<Void>.Continuation
  let releaseStream: AsyncStream<Void>
  let releaseContinuation: AsyncStream<Void>.Continuation

  static func make() -> AsyncGate {
    var enteredCont: AsyncStream<Void>.Continuation?
    let entered = AsyncStream<Void> { enteredCont = $0 }
    var releaseCont: AsyncStream<Void>.Continuation?
    let release = AsyncStream<Void> { releaseCont = $0 }
    guard let enteredCont, let releaseCont else {
      preconditionFailure("Failed to construct AsyncStream gate")
    }
    return AsyncGate(
      enteredStream: entered,
      enteredContinuation: enteredCont,
      releaseStream: release,
      releaseContinuation: releaseCont
    )
  }

  func waitUntilEntered() async {
    var iterator = enteredStream.makeAsyncIterator()
    _ = await iterator.next()
  }

  func release() {
    releaseContinuation.yield()
    releaseContinuation.finish()
  }

  func signalEnteredAndWait() async {
    enteredContinuation.yield()
    enteredContinuation.finish()
    var iterator = releaseStream.makeAsyncIterator()
    _ = await iterator.next()
  }
}

private final class Issue487InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var passwords: [UUID: String]

  init(initialPasswords: [UUID: String] = [:]) {
    self.passwords = initialPasswords
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    lock.withLock { passwords[profileID] }
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.withLock { passwords[profileID] = password }
  }

  func deletePassword(for profileID: UUID) throws {
    _ = lock.withLock { passwords.removeValue(forKey: profileID) }
  }
}

private final class Issue487GatedQBitTransport: RPCTransport, @unchecked Sendable {
  private struct GateSpec {
    let pathSuffix: String
    let attempt: Int
    let gate: AsyncGate
  }

  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []
  private var countsByPath: [String: Int] = [:]
  private var gateSpec: GateSpec?
  private var forbiddenOncePaths: Set<String> = []
  private var failVersionBeforeAuth = false
  private var unsafePreferences = false

  func setGate(pathSuffix: String, attempt: Int = 1, gate: AsyncGate) {
    lock.withLock {
      gateSpec = GateSpec(pathSuffix: pathSuffix, attempt: attempt, gate: gate)
    }
  }

  func setForbiddenOnce(pathSuffix: String) {
    lock.withLock {
      _ = forbiddenOncePaths.insert(pathSuffix)
    }
  }

  func setFailVersionOnceWith403(_ enabled: Bool) {
    lock.withLock {
      failVersionBeforeAuth = enabled
    }
  }

  func setUnsafePreferences(_ enabled: Bool) {
    lock.withLock {
      unsafePreferences = enabled
    }
  }

  func requests(matchingSuffix suffix: String) -> [URLRequest] {
    lock.withLock {
      recordedRequests.filter { $0.url?.path.hasSuffix(suffix) == true }
    }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let path = url.path

    let (gate, shouldForbid, attempt): (AsyncGate?, Bool, Int) = lock.withLock {
      recordedRequests.append(request)
      let matchedKey =
        ["/auth/login", "/app/webapiVersion", "/app/version", "/app/preferences", "/torrents/add"]
        .first { path.hasSuffix($0) } ?? path
      let nextAttempt = countsByPath[matchedKey, default: 0] + 1
      countsByPath[matchedKey] = nextAttempt

      let activeGate: AsyncGate?
      if let spec = gateSpec, path.hasSuffix(spec.pathSuffix), nextAttempt == spec.attempt {
        activeGate = spec.gate
        gateSpec = nil
      } else {
        activeGate = nil
      }

      var forbid = false
      if let key = forbiddenOncePaths.first(where: { path.hasSuffix($0) }) {
        forbiddenOncePaths.remove(key)
        forbid = true
      } else if failVersionBeforeAuth && path.hasSuffix("/app/webapiVersion") && nextAttempt == 1 {
        failVersionBeforeAuth = false
        forbid = true
      }
      return (activeGate, forbid, nextAttempt)
    }

    if let gate {
      await gate.signalEnteredAndWait()
    }

    if shouldForbid {
      let response = try makeHTTPResponse(url: url, statusCode: 403)
      return (Data("Forbidden".utf8), response)
    }

    if path.hasSuffix("/auth/login") {
      let response = try makeHTTPResponse(
        url: url,
        statusCode: 200,
        headers: ["Set-Cookie": "SID=session-\(attempt); Path=/"]
      )
      return (Data("Ok.".utf8), response)
    }
    if path.hasSuffix("/app/webapiVersion") {
      return (Data("2.11.0".utf8), try makeHTTPResponse(url: url, statusCode: 200))
    }
    if path.hasSuffix("/app/version") {
      return (Data("v5.0.0".utf8), try makeHTTPResponse(url: url, statusCode: 200))
    }
    if path.hasSuffix("/app/preferences") {
      let isUnsafe = lock.withLock { unsafePreferences }
      let flag = isUnsafe ? "true" : "false"
      let json = """
        {
          "dht": \(flag),
          "pex": \(flag),
          "lsd": \(flag),
          "save_path": "/downloads",
          "alt_dl_limit": 0,
          "alt_up_limit": 0
        }
        """
      return (
        Data(json.utf8),
        try makeHTTPResponse(
          url: url,
          statusCode: 200,
          headers: ["Content-Type": "application/json"]
        )
      )
    }
    if path.hasSuffix("/app/setPreferences") {
      return (Data("Ok.".utf8), try makeHTTPResponse(url: url, statusCode: 200))
    }
    if path.hasSuffix("/transfer/speedLimitsMode") {
      return (Data("0".utf8), try makeHTTPResponse(url: url, statusCode: 200))
    }
    if path.hasSuffix("/torrents/add") {
      return (Data("Ok.".utf8), try makeHTTPResponse(url: url, statusCode: 200))
    }
    return (Data("Ok.".utf8), try makeHTTPResponse(url: url, statusCode: 200))
  }

  private func makeHTTPResponse(
    url: URL,
    statusCode: Int,
    headers: [String: String]? = nil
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
}

private final class Issue487GatedTransmissionTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedMethods: [String] = []
  private var gateMethod: String?
  private var gateOnAttempt: Int?
  private var gate: AsyncGate?
  private var conflictOnce = false
  private var methodCounts: [String: Int] = [:]

  func setConflictAndGate(attempt: Int = 1, gate: AsyncGate) {
    lock.withLock {
      self.conflictOnce = true
      self.gateMethod = "torrent-add"
      self.gateOnAttempt = attempt
      self.gate = gate
    }
  }

  func setMethodGate(method: String, attempt: Int = 1, gate: AsyncGate) {
    lock.withLock {
      self.gateMethod = method
      self.gateOnAttempt = attempt
      self.gate = gate
    }
  }

  func methods(named name: String) -> [String] {
    lock.withLock { recordedMethods.filter { $0 == name } }
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let bodyObject =
      request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let method = bodyObject?["method"] as? String ?? ""

    let (activeGate, shouldConflict): (AsyncGate?, Bool) = lock.withLock {
      recordedMethods.append(method)
      let attempt = methodCounts[method, default: 0] + 1
      methodCounts[method] = attempt
      let active: AsyncGate?
      if gateMethod == method, gateOnAttempt == attempt, let g = gate {
        active = g
        gateMethod = nil
        gateOnAttempt = nil
        gate = nil
      } else {
        active = nil
      }
      let conflict = method == "torrent-add" && conflictOnce
      if conflict {
        conflictOnce = false
      }
      return (active, conflict)
    }

    if let activeGate {
      await activeGate.signalEnteredAndWait()
    }

    if shouldConflict {
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 409,
          httpVersion: "HTTP/1.1",
          headerFields: ["X-Transmission-Session-Id": "session-487-rotated"]
        )
      )
      return (Data("Conflict".utf8), response)
    }

    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": "application/json",
          "X-Transmission-Session-Id": "session-487-rotated",
        ]
      )
    )
    if method == "session-get" {
      let json = """
        {
          "result": "success",
          "arguments": {
            "rpc-version": 17,
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false
          }
        }
        """
      return (Data(json.utf8), response)
    }
    let json = """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 42,
            "hashString": "0123456789abcdef0123456789abcdef01234567",
            "name": "Example487"
          }
        }
      }
      """
    return (Data(json.utf8), response)
  }
}

@Suite("Issue 487 Routed CLI Submission Check")
struct Issue487RoutedCLISubmissionCheckTests {
  enum TargetMutation: String, CaseIterable, Sendable {
    case changedEndpoint
    case rotatedPassword
    case removedServer
    case newlyHeld
    case unchanged
  }

  private static let trackerHost = "tracker.issue487.example"

  private static func makeQBitProfile(
    id: UUID = UUID(),
    name: String = "QBit487",
    port: Int = 18080,
    password: String = "secret-487"
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: "127.0.0.1",
      port: port,
      username: "admin",
      password: password,
      engine: .qbittorrent
    )
  }

  private static func makeTransmissionProfile(
    id: UUID = UUID(),
    name: String = "Tx487",
    port: Int = 19091
  ) -> ServerProfile {
    ServerProfile(
      id: id,
      name: name,
      host: "127.0.0.1",
      port: port,
      rpcPath: "/transmission/rpc",
      username: "",
      password: "",
      engine: .transmission
    )
  }

  private static func makeMagnet(host: String = trackerHost) -> String {
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2F\(host)%2Fannounce"
  }

  private static func writeTempTorrentFile(host: String = trackerHost) throws -> (
    dir: URL, file: URL
  ) {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-issue-487-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let fileURL = tempDir.appendingPathComponent("fixture.torrent")
    let announce = "https://\(host)/announce"
    let info =
      "d6:lengthi1024e4:name7:fixture12:piece lengthi16384e"
      + "6:pieces20:012345678901234567897:privatei1ee"
    let root = "d8:announce\(announce.utf8.count):\(announce)4:info\(info)e"
    try Data(root.utf8).write(to: fileURL)
    return (tempDir, fileURL)
  }

  private static func applyMutation(
    _ mutation: TargetMutation,
    to target: ServerProfile,
    store: PurePTStore,
    defaults: UserDefaults
  ) throws {
    switch mutation {
    case .changedEndpoint:
      var edited = target
      edited.port = target.port + 100
      try store.upsertProfile(edited, credentialUpdate: .keep)
    case .rotatedPassword:
      var edited = target
      edited.password = "\(target.password)-rotated"
      try store.upsertProfile(edited, credentialUpdate: .set)
    case .removedServer:
      try store.deleteProfile(id: target.id)
    case .newlyHeld:
      RestoreSafetyHoldState(heldProfileIDs: [target.id]).save(to: defaults)
    case .unchanged:
      break
    }
  }

  private static func expectRoutingHeld(_ error: Error) {
    guard let automationError = error as? PurePTAutomationError,
      case .routingHeld = automationError
    else {
      Issue.record("Expected PurePTAutomationError.routingHeld, got \(error)")
      return
    }
  }

  @Test(
    "Delayed qBittorrent webapiVersion rechecks routed .torrent file add",
    arguments: TargetMutation.allCases
  )
  func delayedWebAPIVersionRechecksRoutedFileAdd(mutation: TargetMutation) async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-487-version-\(mutation.rawValue)"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }
    let fixture = try Self.writeTempTorrentFile()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedQBitTransport()
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/app/webapiVersion", attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: fixture.file.path,
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try Self.applyMutation(mutation, to: target, store: store, defaults: isolated.defaults)
    gate.release()

    if mutation == .unchanged {
      let result = try await task.value
      #expect(result.serverID == target.id)
      #expect(result.paused)
      #expect(transport.requests(matchingSuffix: "/torrents/add").count == 1)
    } else {
      do {
        _ = try await task.value
        Issue.record("Expected routingHeld for mutation \(mutation.rawValue)")
      } catch {
        Self.expectRoutingHeld(error)
      }
      #expect(transport.requests(matchingSuffix: "/torrents/add").isEmpty)
    }
  }

  @Test(
    "Delayed qBittorrent login rechecks routed magnet add",
    arguments: TargetMutation.allCases
  )
  func delayedLoginRechecksRoutedMagnetAdd(mutation: TargetMutation) async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-487-login-\(mutation.rawValue)"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedQBitTransport()
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/auth/login", attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try Self.applyMutation(mutation, to: target, store: store, defaults: isolated.defaults)
    gate.release()

    if mutation == .unchanged {
      let result = try await task.value
      #expect(result.serverID == target.id)
      #expect(transport.requests(matchingSuffix: "/torrents/add").count == 1)
    } else {
      do {
        _ = try await task.value
        Issue.record("Expected routingHeld for mutation \(mutation.rawValue)")
      } catch {
        Self.expectRoutingHeld(error)
      }
      #expect(transport.requests(matchingSuffix: "/torrents/add").isEmpty)
    }
  }

  @Test(
    "qBittorrent 403 re-auth on version lookup rechecks routed target",
    arguments: TargetMutation.allCases
  )
  func qbitVersion403ReauthRechecksRoutedTarget(mutation: TargetMutation) async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-487-ver403-\(mutation.rawValue)"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }
    let fixture = try Self.writeTempTorrentFile()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedQBitTransport()
    transport.setFailVersionOnceWith403(true)
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/auth/login", attempt: 2, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: fixture.file.path,
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try Self.applyMutation(mutation, to: target, store: store, defaults: isolated.defaults)
    gate.release()

    if mutation == .unchanged {
      let result = try await task.value
      #expect(result.serverID == target.id)
      #expect(transport.requests(matchingSuffix: "/torrents/add").count == 1)
    } else {
      do {
        _ = try await task.value
        Issue.record("Expected routingHeld for mutation \(mutation.rawValue)")
      } catch {
        Self.expectRoutingHeld(error)
      }
      #expect(transport.requests(matchingSuffix: "/torrents/add").isEmpty)
    }
  }

  @Test(
    "qBittorrent 403 re-auth on torrents/add retry rechecks routed target",
    arguments: TargetMutation.allCases
  )
  func qbitAdd403ReauthRechecksRoutedTarget(mutation: TargetMutation) async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-487-add403-\(mutation.rawValue)"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedQBitTransport()
    let warmedBackend = QBittorrentBackend(profile: target, transport: transport)
    _ = try await warmedBackend.getSession()

    transport.setForbiddenOnce(pathSuffix: "/torrents/add")
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/auth/login", attempt: 2, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { _ in warmedBackend }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try Self.applyMutation(mutation, to: target, store: store, defaults: isolated.defaults)
    gate.release()

    if mutation == .unchanged {
      let result = try await task.value
      #expect(result.serverID == target.id)
      #expect(transport.requests(matchingSuffix: "/torrents/add").count == 2)
    } else {
      do {
        _ = try await task.value
        Issue.record("Expected routingHeld for mutation \(mutation.rawValue)")
      } catch {
        Self.expectRoutingHeld(error)
      }
      #expect(transport.requests(matchingSuffix: "/torrents/add").count == 1)
    }
  }

  @Test(
    "Transmission 409 session retry rechecks routed add target",
    arguments: TargetMutation.allCases
  )
  func transmission409RetryRechecksRoutedTarget(mutation: TargetMutation) async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(
      scope: "issue-487-tx409-\(mutation.rawValue)"
    )
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeTransmissionProfile()
    let credentials = Issue487InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .keep)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedTransmissionTransport()
    let gate = AsyncGate.make()
    transport.setConflictAndGate(attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try Self.applyMutation(mutation, to: target, store: store, defaults: isolated.defaults)
    gate.release()

    if mutation == .unchanged {
      let result = try await task.value
      #expect(result.serverID == target.id)
      #expect(transport.methods(named: "torrent-add").count == 2)
    } else {
      do {
        _ = try await task.value
        Issue.record("Expected routingHeld for mutation \(mutation.rawValue)")
      } catch {
        Self.expectRoutingHeld(error)
      }
      #expect(transport.methods(named: "torrent-add").count == 1)
    }
  }

  @Test("Explicit --category routed add rechecks restore hold on delayed webapiVersion")
  func explicitCategoryRechecksRestoreHold() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-487-category-hold")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)

    let transport = Issue487GatedQBitTransport()
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/app/webapiVersion", attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        category: "Movies",
        routeByTracker: false
      )
    }

    await gate.waitUntilEntered()
    RestoreSafetyHoldState(heldProfileIDs: [target.id]).save(to: isolated.defaults)
    gate.release()

    do {
      _ = try await task.value
      Issue.record("Expected routingHeld when server is held during explicit category add")
    } catch {
      Self.expectRoutingHeld(error)
    }
    #expect(transport.requests(matchingSuffix: "/torrents/add").isEmpty)
  }

  @Test("Deleting sole persisted defaultLocal server mid-flight stops routed retry")
  func deletingSolePersistedDefaultLocalStopsRetry() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-487-delete-default-local")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = ServerProfile.defaultLocal
    let credentials = Issue487InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .keep)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedTransmissionTransport()
    let gate = AsyncGate.make()
    transport.setConflictAndGate(attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    try store.deleteProfile(id: target.id)
    gate.release()

    do {
      _ = try await task.value
      Issue.record("Expected routingHeld when sole persisted defaultLocal profile is deleted")
    } catch {
      Self.expectRoutingHeld(error)
    }
    #expect(transport.methods(named: "torrent-add").count == 1)
  }

  @Test("Unpaused qBittorrent routed add stops before setPreferences when target mutates")
  func unpausedQBitAddStopsBeforePTSafeEnforcementOnMutation() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-487-qbit-pt-safe-gate")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeQBitProfile()
    let credentials = Issue487InMemoryCredentialStore(initialPasswords: [target.id: "secret-487"])
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .set)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedQBitTransport()
    transport.setUnsafePreferences(true)
    let gate = AsyncGate.make()
    transport.setGate(pathSuffix: "/app/preferences", attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { QBittorrentBackend(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: false,
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    var rotated = target
    rotated.password = "secret-487-rotated"
    try store.upsertProfile(rotated, credentialUpdate: .set)
    gate.release()

    do {
      _ = try await task.value
      Issue.record("Expected routingHeld when server mutates during PT Safe check")
    } catch {
      Self.expectRoutingHeld(error)
    }
    #expect(transport.requests(matchingSuffix: "/app/setPreferences").isEmpty)
    #expect(transport.requests(matchingSuffix: "/torrents/add").isEmpty)
  }

  @Test("Transmission routed add with labels stops during session-get when target mutates")
  func transmissionLabelsAddStopsDuringSessionGetOnMutation() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-487-tx-labels-session-gate")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let target = Self.makeTransmissionProfile()
    let credentials = Issue487InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: credentials)
    try store.upsertProfile(target, credentialUpdate: .keep)
    store.setSelectedProfileID(target.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "Site487",
        hostRules: [TrackerHostRule(host: Self.trackerHost, matchKind: .exact)],
        serverID: target.id
      )
    ])

    let transport = Issue487GatedTransmissionTransport()
    let gate = AsyncGate.make()
    transport.setMethodGate(method: "session-get", attempt: 1, gate: gate)
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { TransmissionRPCClient(profile: $0, transport: transport) }
    )

    let task = Task {
      try await service.addTorrent(
        source: Self.makeMagnet(),
        paused: true,
        labels: ["movies"],
        routeByTracker: true
      )
    }

    await gate.waitUntilEntered()
    RestoreSafetyHoldState(heldProfileIDs: [target.id]).save(to: isolated.defaults)
    gate.release()

    do {
      _ = try await task.value
      Issue.record("Expected routingHeld when server is held during session-get")
    } catch {
      Self.expectRoutingHeld(error)
    }
    #expect(transport.methods(named: "session-get").count == 1)
    #expect(transport.methods(named: "torrent-add").isEmpty)
  }
}
