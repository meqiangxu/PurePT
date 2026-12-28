import Foundation
import PurePTCore
import Security
import Testing

@testable import PurePT

private actor Issue380RecordingRPCTransport: RPCTransport {
  private var requestCountValue = 0

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    requestCountValue += 1
    guard
      let response = HTTPURLResponse(
        url: request.url ?? URL(fileURLWithPath: "/"),
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data("{\"result\":\"success\",\"arguments\":{}}".utf8), response)
  }

  func requestCount() -> Int {
    requestCountValue
  }
}

private final class Issue380CountingRSSTransport: RSSHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var requestedURLs: [String] = []

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let urlString = request.url?.absoluteString ?? ""
    lock.withLock {
      requestedURLs.append(urlString)
    }

    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0"><channel><title>Feed</title>
      <item><title>Sample</title><guid>item-1</guid>
      <enclosure url="https://tracker.example/dl/1.torrent" type="application/x-bittorrent"/>
      </item></channel></rss>
      """
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data(xml.utf8), response)
  }

  func urls() -> [String] {
    lock.withLock { requestedURLs }
  }
}

private final class Issue380CountingPushTransport: PushHTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var deliveredURLs: [String] = []

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let urlString = request.url?.absoluteString ?? ""
    lock.withLock {
      deliveredURLs.append(urlString)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (Data("{\"code\":200,\"message\":\"ok\"}".utf8), response)
  }

  func urls() -> [String] {
    lock.withLock { deliveredURLs }
  }
}

@Suite("Issue #380 Keychain Upgrade Recovery Tests")
struct Issue380KeychainUpgradeRecoveryTests {
  private func makeProfile(name: String, host: String) -> ServerProfile {
    ServerProfile(
      id: UUID(),
      name: name,
      host: host,
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "",
      fleetMonitoringEnabled: true,
      engine: .transmission
    )
  }

  @Test("Server credential failure suspends polling, preserves profile, and recovers cleanly")
  @MainActor
  func serverCredentialFailureIsolationAndRecovery() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-server")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Server A", host: "127.0.0.1")
    let profileB = makeProfile(name: "Server B", host: "127.0.0.2")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([profileA, profileB])
    store.setSelectedProfileID(profileA.id)

    let credentials = InMemoryCredentialStore(
      initialPasswords: [profileA.id: "secret-a", profileB.id: "secret-b"],
      forcedLoadErrorsByProfileID: [
        profileA.id: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      ]
    )
    let transport = Issue380RecordingRPCTransport()
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: credentials
    )

    // Profiles preserved (no fallback to .defaultLocal).
    #expect(state.profiles.map(\.id) == [profileA.id, profileB.id])
    #expect(state.serverCredentialFailures[profileA.id]?.kind == .denied)
    #expect(state.serverCredentialFailures[profileB.id] == nil)
    #expect(state.hasKeychainRecoveryIssues)

    // Automatic refresh for failed active profile is suspended without RPC calls.
    let didRefresh = await state.performRefresh(
      forceSessionFetch: true,
      forceFullSync: true,
      isManual: false
    )
    #expect(!didRefresh)
    #expect(await transport.requestCount() == 0)

    // Unrelated edit preserves failure state and Keychain entry.
    var edited = profileA
    edited.name = "Server A Renamed"
    edited.password = ""
    let editStatus = state.updateProfile(edited, clearStoredPasswordIfEmpty: false)
    #expect(editStatus == .skippedUnchangedDueToLoadFailure)
    #expect(state.serverCredentialFailures[profileA.id]?.kind == .denied)
    #expect(credentials.snapshot()[profileA.id] == "secret-a")

    // Retry while still denied keeps classified failure.
    #expect(!state.retryServerCredentialAccess(for: profileA.id))
    #expect(state.serverCredentialFailures[profileA.id]?.kind == .denied)

    // Empty replacement is rejected without deleting the unreadable item or clearing failure state.
    let emptyReplaceStatus = state.replaceServerPassword("", for: profileA.id)
    #expect(emptyReplaceStatus.isFailure)
    #expect(state.serverCredentialFailures[profileA.id]?.kind == .denied)
    #expect(credentials.snapshot()[profileA.id] == "secret-a")

    // Explicit replacement clears failure and updates stored password.
    let replaceStatus = state.replaceServerPassword("new-secret-a", for: profileA.id)
    #expect(replaceStatus == .saved)
    #expect(state.serverCredentialFailures[profileA.id] == nil)
    #expect(credentials.snapshot()[profileA.id] == "new-secret-a")
    #expect(!state.hasKeychainRecoveryIssues)
  }

  @Test("RSS credential failure suspends only affected scheduled feed and recovers")
  @MainActor
  func rssCredentialFailureIsolationAndRecovery() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-rss")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let feedA = RSSFeed(
      id: UUID(),
      name: "Feed A",
      redactedURLPreview: "https://a.example/rss?passkey=***",
      isEnabled: true
    )
    let feedB = RSSFeed(
      id: UUID(),
      name: "Feed B",
      redactedURLPreview: "https://b.example/rss?passkey=***",
      isEnabled: true
    )
    let credentials = InMemoryCredentialStore(
      initialPasswords: [
        feedA.id: "https://a.example/rss?passkey=secretA",
        feedB.id: "https://b.example/rss?passkey=secretB",
      ],
      forcedLoadErrorsByProfileID: [
        feedA.id: KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled)
      ]
    )
    let rssTransport = Issue380CountingRSSTransport()
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore(),
      rssCredentialStore: credentials,
      rssHTTPTransport: rssTransport
    )
    state.rssFeeds = [feedA, feedB]
    state.connectionState = .connected

    // First manual poll records cancelled failure for Feed A while Feed B succeeds.
    await state.pollAllEnabledRSSFeeds(dueOnly: false)
    #expect(state.rssCredentialFailures[feedA.id]?.kind == .cancelled)
    #expect(state.rssCredentialFailures[feedB.id] == nil)
    #expect(rssTransport.urls().count == 1)

    // Scheduled dueOnly poll skips Feed A (no prompt loop) while Feed B continues when due.
    if let indexB = state.rssFeeds.firstIndex(where: { $0.id == feedB.id }) {
      state.rssFeeds[indexB].lastFetchedAt = .distantPast
    }
    await state.pollAllEnabledRSSFeeds(dueOnly: true)
    #expect(rssTransport.urls().count == 2)
    #expect(state.rssCredentialFailures[feedA.id]?.kind == .cancelled)

    // Unrelated metadata edit preserves inaccessible Keychain URL.
    var renamedFeedA = feedA
    renamedFeedA.name = "Feed A Renamed"
    #expect(state.saveRSSFeed(renamedFeedA, rawURL: nil))
    #expect(state.rssCredentialFailures[feedA.id]?.kind == .cancelled)
    #expect(credentials.snapshot()[feedA.id] == "https://a.example/rss?passkey=secretA")

    // Explicit URL replacement clears failure and replaces secret cleanly.
    #expect(state.saveRSSFeed(renamedFeedA, rawURL: "https://a.example/rss?passkey=newSecret"))
    #expect(state.rssCredentialFailures[feedA.id] == nil)
    #expect(credentials.snapshot()[feedA.id] == "https://a.example/rss?passkey=newSecret")
  }

  @Test("Push credential failure suspends only affected channel and preserves metadata edits")
  @MainActor
  func pushCredentialFailureIsolationAndRecovery() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-push")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let channelA = PushChannelConfig(id: UUID(), name: "Bark A", kind: .bark, isEnabled: true)
    let channelB = PushChannelConfig(id: UUID(), name: "Bark B", kind: .bark, isEnabled: true)
    let secretsA = PushChannelSecrets(barkServerURL: "https://a.example", barkDeviceKey: "key-a")
    let secretsB = PushChannelSecrets(barkServerURL: "https://b.example", barkDeviceKey: "key-b")
    let jsonA = try #require(String(data: JSONEncoder().encode(secretsA), encoding: .utf8))
    let jsonB = try #require(String(data: JSONEncoder().encode(secretsB), encoding: .utf8))

    let secretStore = InMemoryCredentialStore(
      initialSecrets: [channelA.id.uuidString: jsonA, channelB.id.uuidString: jsonB],
      forcedLoadErrorsByKey: [
        channelA.id.uuidString: KeychainCredentialStoreError.unexpectedStatus(
          errSecInteractionNotAllowed
        )
      ]
    )
    let pushTransport = Issue380CountingPushTransport()
    let state = AppState(
      userDefaults: defaults,
      autoStartPolling: false,
      credentialStore: InMemoryCredentialStore(),
      pushSecretStore: secretStore,
      pushTransport: pushTransport
    )
    state.pushNotificationSettings = PushNotificationSettings(
      isEnabled: true,
      channels: [channelA, channelB]
    )

    let event = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: UUID(),
      serverName: "Local",
      torrentName: "Test",
      title: "Done",
      subtitle: "Local",
      body: "Completed"
    )
    state.enqueuePushEvents([event])
    await state.waitForPendingPushDeliveriesForTesting()

    #expect(state.pushCredentialFailures[channelA.id]?.kind == .locked)
    #expect(state.pushCredentialFailures[channelB.id] == nil)
    #expect(pushTransport.urls().count == 1)
    #expect(pushTransport.urls().first?.contains("b.example") == true)

    // Unrelated metadata save preserves secret and failure state.
    var editedChannelA = channelA
    editedChannelA.name = "Bark A Renamed"
    state.savePushChannelMetadata(editedChannelA)
    #expect(state.pushCredentialFailures[channelA.id]?.kind == .locked)
    #expect(secretStore.secretSnapshot()[channelA.id.uuidString] == jsonA)

    // Subsequent enqueue suspends channelA while channelB still delivers.
    state.enqueuePushEvents([event])
    await state.waitForPendingPushDeliveriesForTesting()
    #expect(pushTransport.urls().count == 2)

    // Clearing error and retrying restores channelA.
    secretStore.setForcedLoadError(nil, forKey: channelA.id.uuidString)
    #expect(state.retryPushChannelCredentialAccess(for: channelA.id))
    #expect(state.pushCredentialFailures[channelA.id] == nil)
  }

  @Test("PurePTAutomationService lists servers without Keychain reads and classifies failures")
  func automationServiceClassifiesKeychainFailures() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-automation")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profile = makeProfile(name: "Locked Server", host: "127.0.0.1")
    let credentials = InMemoryCredentialStore(
      initialPasswords: [profile.id: "top-secret"],
      forcedLoadErrorsByProfileID: [
        profile.id: KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)
      ]
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)

    let service = PurePTAutomationService(store: store)
    let servers = service.listServers()
    #expect(servers.count == 1)
    #expect(servers.first?.name == "Locked Server")

    do {
      _ = try await service.getStatus(server: profile.id.uuidString)
      Issue.record("Expected getStatus to fail on locked Keychain")
    } catch {
      let message = error.localizedDescription
      #expect(!message.contains("top-secret"))
      #expect(message.contains("\(errSecInteractionNotAllowed)"))
      #expect(credentials.snapshot()[profile.id] == "top-secret")
    }
  }
}
