import Foundation
import PurePTCore
import Testing

private struct Issue418CredentialDeniedError: LocalizedError, Sendable {
  let profileID: UUID
  var errorDescription: String? { "Keychain access denied for \(profileID.uuidString)" }
}

private final class Issue418SpyCredentialStore: CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var passwords: [UUID: String]
  private let failingLoadIDs: Set<UUID>
  private var recordedLoadIDs: [UUID] = []

  init(initialPasswords: [UUID: String] = [:], failingLoadIDs: Set<UUID> = []) {
    self.passwords = initialPasswords
    self.failingLoadIDs = failingLoadIDs
  }

  func loadPassword(for profileID: UUID) throws -> String? {
    let shouldFail: Bool = lock.withLock {
      recordedLoadIDs.append(profileID)
      return failingLoadIDs.contains(profileID)
    }
    if shouldFail {
      throw Issue418CredentialDeniedError(profileID: profileID)
    }
    return lock.withLock { passwords[profileID] }
  }

  func savePassword(_ password: String, for profileID: UUID) throws {
    lock.withLock { passwords[profileID] = password }
  }

  func deletePassword(for profileID: UUID) throws {
    _ = lock.withLock { passwords.removeValue(forKey: profileID) }
  }

  var loadIDs: [UUID] {
    lock.withLock { recordedLoadIDs }
  }
}

private final class Issue418StubRPCTransport: RPCTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var recordedRequests: [URLRequest] = []

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    lock.withLock { recordedRequests.append(request) }
    let url = try #require(request.url)

    if url.path.contains("/api/v2/") {
      let headers: [String: String] =
        url.path.hasSuffix("/auth/login")
        ? ["Set-Cookie": "SID=stub-session; Path=/"]
        : ["Content-Type": "application/json"]
      let response = try #require(
        HTTPURLResponse(
          url: url,
          statusCode: 200,
          httpVersion: "HTTP/1.1",
          headerFields: headers
        )
      )
      if url.path.hasSuffix("/app/preferences") {
        let json = """
          {
            "dht": false,
            "pex": false,
            "lsd": false,
            "save_path": "/downloads",
            "alt_dl_limit": 0,
            "alt_up_limit": 0
          }
          """
        return (Data(json.utf8), response)
      }
      if url.path.hasSuffix("/app/version") {
        return (Data("v5.0.0".utf8), response)
      }
      if url.path.hasSuffix("/app/webapiVersion") {
        return (Data("2.11.0".utf8), response)
      }
      if url.path.hasSuffix("/torrents/add") {
        return (Data("Ok.".utf8), response)
      }
      return (Data("Ok.".utf8), response)
    }

    let response = try #require(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": "application/json",
          "X-Transmission-Session-Id": "session-418",
        ]
      )
    )
    let json = """
      {
        "result": "success",
        "arguments": {
          "torrent-added": {
            "id": 7,
            "hashString": "0123456789abcdef0123456789abcdef01234567",
            "name": "Example"
          }
        }
      }
      """
    return (Data(json.utf8), response)
  }

  var requests: [URLRequest] {
    lock.withLock { recordedRequests }
  }
}

private final class Issue418BackendRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recordedProfiles: [ServerProfile] = []

  func record(_ profile: ServerProfile) {
    lock.withLock { recordedProfiles.append(profile) }
  }

  var profiles: [ServerProfile] {
    lock.withLock { recordedProfiles }
  }
}

@Suite("Issue 418 Routed CLI Target Credential Resolution")
struct Issue418RoutedCLITargetTests {
  private static func makeMagnet(trackerHost: String) -> String {
    "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
      + "&tr=https%3A%2F%2F\(trackerHost)%2Fannounce"
  }

  private static func makeServer(
    name: String,
    engine: EngineKind = .transmission,
    host: String,
    port: Int,
    username: String = "rpcuser",
    password: String = ""
  ) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: port,
      username: username,
      password: password,
      engine: engine
    )
  }

  @Test("Explicit --server B --route-by-tracker skips held/unreadable active server A credentials")
  func explicitServerWithRouteByTrackerSkipsActiveServerCredentials() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-418-explicit-server")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(
      name: "ServerA",
      host: "127.0.0.1",
      port: 9091,
      password: "secret-a"
    )
    let serverB = Self.makeServer(
      name: "ServerB",
      host: "127.0.0.2",
      port: 9092,
      password: "secret-b"
    )
    let spy = Issue418SpyCredentialStore(
      initialPasswords: [serverB.id: "secret-b"],
      failingLoadIDs: [serverA.id]
    )
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: spy)
    try store.upsertProfile(serverA, credentialUpdate: .keep)
    try store.upsertProfile(serverB, credentialUpdate: .set)
    store.setSelectedProfileID(serverA.id)
    RestoreSafetyHoldState(heldProfileIDs: [serverA.id]).save(to: isolated.defaults)

    let transport = Issue418StubRPCTransport()
    let recorder = Issue418BackendRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        recorder.record(profile)
        return TransmissionRPCClient(profile: profile, transport: transport)
      }
    )

    let result = try await service.addTorrent(
      server: serverB.name,
      source: Self.makeMagnet(trackerHost: "tracker.unmatched.example"),
      paused: true,
      routeByTracker: true
    )

    #expect(result.serverID == serverB.id)
    #expect(!spy.loadIDs.contains(serverA.id))
    #expect(spy.loadIDs.contains(serverB.id))
    #expect(recorder.profiles.map(\.id) == [serverB.id])
    #expect(recorder.profiles.first?.password == "secret-b")
    #expect(transport.requests.count == 1)
  }

  @Test("Tracker-routed add to B skips held/unreadable active server A credentials")
  func trackerRoutedToBSkipsActiveServerCredentials() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-418-tracker-routed")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(
      name: "ServerA",
      host: "127.0.0.1",
      port: 9091,
      password: "secret-a"
    )
    let serverB = Self.makeServer(
      name: "ServerB",
      host: "127.0.0.2",
      port: 9092,
      password: "secret-b"
    )
    let spy = Issue418SpyCredentialStore(
      initialPasswords: [serverB.id: "secret-b"],
      failingLoadIDs: [serverA.id]
    )
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: spy)
    try store.upsertProfile(serverA, credentialUpdate: .keep)
    try store.upsertProfile(serverB, credentialUpdate: .set)
    store.setSelectedProfileID(serverA.id)
    try store.saveTrackerProfiles([
      TrackerProfile(
        id: UUID(),
        displayName: "SiteB",
        hostRules: [TrackerHostRule(host: "tracker.b.example", matchKind: .exact)],
        serverID: serverB.id
      )
    ])
    RestoreSafetyHoldState(heldProfileIDs: [serverA.id]).save(to: isolated.defaults)

    let transport = Issue418StubRPCTransport()
    let recorder = Issue418BackendRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        recorder.record(profile)
        return TransmissionRPCClient(profile: profile, transport: transport)
      }
    )

    let result = try await service.addTorrent(
      source: Self.makeMagnet(trackerHost: "tracker.b.example"),
      paused: true,
      routeByTracker: true
    )

    #expect(result.serverID == serverB.id)
    #expect(!spy.loadIDs.contains(serverA.id))
    #expect(spy.loadIDs.contains(serverB.id))
    #expect(recorder.profiles.map(\.id) == [serverB.id])
    #expect(recorder.profiles.first?.password == "secret-b")
    #expect(transport.requests.count == 1)
  }

  @Test("Explicit --server B --category holds without reading active server A credentials")
  func explicitServerWithCategorySkipsActiveServerCredentials() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-418-explicit-category")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(
      name: "ServerA",
      host: "127.0.0.1",
      port: 9091
    )
    let serverB = Self.makeServer(
      name: "ServerB",
      engine: .transmission,
      host: "127.0.0.2",
      port: 9092,
      password: "secret-b"
    )
    let spy = Issue418SpyCredentialStore(
      initialPasswords: [serverB.id: "secret-b"],
      failingLoadIDs: [serverA.id]
    )
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: spy)
    try store.upsertProfile(serverA, credentialUpdate: .keep)
    try store.upsertProfile(serverB, credentialUpdate: .set)
    store.setSelectedProfileID(serverA.id)
    RestoreSafetyHoldState(heldProfileIDs: [serverA.id]).save(to: isolated.defaults)

    let transport = Issue418StubRPCTransport()
    let recorder = Issue418BackendRecorder()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        recorder.record(profile)
        return TransmissionRPCClient(profile: profile, transport: transport)
      }
    )

    do {
      _ = try await service.addTorrent(
        server: serverB.name,
        source: Self.makeMagnet(trackerHost: "tracker.unmatched.example"),
        paused: true,
        category: "Movies"
      )
      Issue.record("Expected routingHeld for unsupported category capability")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld(let detail) = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
      #expect(detail.contains("Movies"))
    }

    #expect(spy.loadIDs.isEmpty)
    #expect(recorder.profiles.isEmpty)
    #expect(transport.requests.isEmpty)
  }

  @Test("Unmatched routed import falling back to held A is blocked without reading credentials")
  func unmatchedFallbackToHeldABlockedWithoutCredentialRead() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-418-fallback-held-a")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(name: "ServerA", host: "127.0.0.1", port: 9091)
    let serverB = Self.makeServer(name: "ServerB", host: "127.0.0.2", port: 9092)
    let spy = Issue418SpyCredentialStore(
      initialPasswords: [serverB.id: "secret-b"],
      failingLoadIDs: [serverA.id]
    )
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: spy)
    try store.upsertProfile(serverA, credentialUpdate: .keep)
    try store.upsertProfile(serverB, credentialUpdate: .keep)
    store.setSelectedProfileID(serverA.id)
    RestoreSafetyHoldState(heldProfileIDs: [serverA.id]).save(to: isolated.defaults)

    let transport = Issue418StubRPCTransport()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        TransmissionRPCClient(profile: profile, transport: transport)
      }
    )

    do {
      _ = try await service.addTorrent(
        source: Self.makeMagnet(trackerHost: "tracker.unmatched.example"),
        paused: true,
        routeByTracker: true
      )
      Issue.record("Expected routingHeld when falling back to held server A")
    } catch let error as PurePTAutomationError {
      guard case .routingHeld = error else {
        Issue.record("Expected routingHeld, got \(error)")
        return
      }
    }

    #expect(spy.loadIDs.isEmpty)
    #expect(transport.requests.isEmpty)
  }

  @Test("Unmatched routed import falling back to unheld A with denied Keychain is blocked")
  func unmatchedFallbackToCredentialFailureABlocked() async throws {
    let isolated = try CoreTestUserDefaults.makeIsolated(scope: "issue-418-fallback-denied-a")
    defer {
      CoreTestUserDefaults.cleanup(defaults: isolated.defaults, suiteName: isolated.suiteName)
    }

    let serverA = Self.makeServer(name: "ServerA", host: "127.0.0.1", port: 9091)
    let serverB = Self.makeServer(name: "ServerB", host: "127.0.0.2", port: 9092)
    let spy = Issue418SpyCredentialStore(
      initialPasswords: [serverB.id: "secret-b"],
      failingLoadIDs: [serverA.id]
    )
    let store = PurePTStore(userDefaults: isolated.defaults, credentialStore: spy)
    try store.upsertProfile(serverA, credentialUpdate: .keep)
    try store.upsertProfile(serverB, credentialUpdate: .keep)
    store.setSelectedProfileID(serverA.id)

    let transport = Issue418StubRPCTransport()
    let service = PurePTAutomationService(
      store: store,
      backendFactory: { profile in
        TransmissionRPCClient(profile: profile, transport: transport)
      }
    )

    do {
      _ = try await service.addTorrent(
        source: Self.makeMagnet(trackerHost: "tracker.unmatched.example"),
        paused: true,
        routeByTracker: true
      )
      Issue.record("Expected storeError(.credentialLoadFailed) when falling back to A")
    } catch let error as PurePTAutomationError {
      guard case .storeError(.credentialLoadFailed(let profileName, _)) = error else {
        Issue.record("Expected storeError(.credentialLoadFailed), got \(error)")
        return
      }
      #expect(profileName == serverA.name)
    }

    #expect(spy.loadIDs == [serverA.id])
    #expect(transport.requests.isEmpty)
  }
}
