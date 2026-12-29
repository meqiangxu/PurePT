import Foundation
import Security
import Testing

@testable import PurePT
@testable import PurePTCore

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
  private let gate: BoundedRequestGate?

  init(gate: BoundedRequestGate? = nil) {
    self.gate = gate
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let urlString = request.url?.absoluteString ?? ""
    lock.withLock {
      requestedURLs.append(urlString)
    }
    try await gate?.enterAndWait()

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
  let gate: BoundedRequestGate?

  init(gate: BoundedRequestGate? = nil) {
    self.gate = gate
  }

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let urlString = request.url?.absoluteString ?? ""
    lock.withLock {
      deliveredURLs.append(urlString)
    }
    try await gate?.enterAndWait()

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

    credentials.setForcedSaveError(
      KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled))
    #expect(state.replaceServerPassword("cancelled", for: profileA.id).isFailure)
    credentials.setForcedSaveError(nil)
    state.persistProfiles()
    #expect(credentials.snapshot()[profileA.id] == "secret-a")
    #expect(state.hasFailedCredentialLoad(for: profileA.id))
    #expect(!state.hasPendingCredentialSave(for: profileA.id))

    // Explicit replacement clears failure and updates stored password.
    let replaceStatus = state.replaceServerPassword("new-secret-a", for: profileA.id)
    #expect(replaceStatus == .saved)
    #expect(state.serverCredentialFailures[profileA.id] == nil)
    #expect(credentials.snapshot()[profileA.id] == "new-secret-a")
    let merged = ServerProfileDraftPolicy.syncExternalPaths(
      into: edited, from: state.profiles.first)
    #expect(merged.password == "new-secret-a")
    #expect(merged.name == edited.name)
    #expect(!state.hasKeychainRecoveryIssues)
  }

  @Test("Reverting an unreadable draft before external recovery preserves the password")
  @MainActor
  func revertedPasswordDraft() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-reverted-draft")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let profile = makeProfile(name: "Original", host: "original.example")
    let credentials = InMemoryCredentialStore(
      initialPasswords: [profile.id: "original"],
      forcedLoadErrorsByProfileID: [
        profile.id: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      ])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([profile])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults,
      autoStartPolling: false, credentialStore: credentials)
    var draft = state.selectedProfile
    let originalPassword = draft.password
    #expect(originalPassword.isEmpty)
    draft.password = "temporary"
    let replacement = ServerProfileDraftPolicy.syncExternalPaths(
      into: draft, from: state.selectedProfile, originalPassword: originalPassword)
    #expect(replacement.password == "temporary")
    draft.password = ""
    credentials.setForcedLoadError(nil, for: profile.id)
    #expect(state.retryServerCredentialAccess(for: profile.id))
    draft.name = "Renamed"
    let merged = ServerProfileDraftPolicy.syncExternalPaths(
      into: draft, from: state.selectedProfile, originalPassword: originalPassword)
    #expect(merged.password == "original")
    let cleared = ServerProfileDraftPolicy.syncExternalPaths(
      into: draft, from: state.selectedProfile, originalPassword: originalPassword,
      clearRequested: true)
    #expect(cleared.password.isEmpty)
    #expect(state.updateProfile(merged) == .saved)
    #expect(state.selectedProfile.name == "Renamed")
    #expect(credentials.snapshot()[profile.id] == "original")
  }

  @Test("A scheduled batch skips a feed denied while an earlier request was running")
  @MainActor
  func deniedDuringScheduledBatch() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-rss-batch")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let first = RSSFeed(
      name: "First", redactedURLPreview: "https://first.example/rss", isEnabled: true)
    let next = RSSFeed(
      name: "Next", redactedURLPreview: "https://next.example/rss", isEnabled: true)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [first.id: first.redactedURLPreview, next.id: next.redactedURLPreview],
      forcedLoadErrorsByProfileID: [
        next.id: KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled)
      ])
    let gate = BoundedRequestGate(operation: "first scheduled feed")
    let transport = Issue380CountingRSSTransport(gate: gate)
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false, rssCredentialStore: credentials,
      rssHTTPTransport: transport)
    state.rssFeeds = [first, next]
    let batch = Task { await state.pollAllEnabledRSSFeeds(dueOnly: true) }
    do {
      try await gate.waitUntilEntered()
      await state.testFetchRSSFeed(id: next.id)
      #expect(state.rssCredentialFailures[next.id]?.kind == .cancelled)
      credentials.setForcedLoadError(nil, for: next.id)
    } catch {
      await gate.release()
      await batch.value
      throw error
    }
    await gate.release()
    await batch.value
    #expect(transport.urls() == [first.redactedURLPreview])
    #expect(state.rssCredentialFailures[next.id]?.kind == .cancelled)
    await state.pollRSSFeed(id: next.id)
    #expect(transport.urls().count == 2)
    #expect(state.rssCredentialFailures[next.id] == nil)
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

    renamedFeedA.hasCompletedInitialBaseline = true
    renamedFeedA.seenItemKeys = ["old"]
    state.rssFeeds[0] = renamedFeedA
    // Explicit URL replacement clears failure and replaces secret cleanly.
    #expect(state.saveRSSFeed(renamedFeedA, rawURL: "https://a.example/rss?passkey=newSecret"))
    #expect(state.rssCredentialFailures[feedA.id] == nil)
    #expect(!state.rssFeeds[0].hasCompletedInitialBaseline)
    #expect(state.rssFeeds[0].seenItemKeys.isEmpty)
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

  @Test("Settings preserve only untouched credentials for a compatible channel")
  @MainActor
  func settingsRecoveryDrafts() throws {
    let channel = PushChannelConfig(name: "Example", kind: .telegram)
    var draft = channel
    draft.name = "Renamed"
    #expect(
      PushChannelEditorSheet.canPreserveSecrets(
        existing: channel, draft: draft, secrets: PushChannelSecrets()))
    #expect(
      !PushChannelEditorSheet.canPreserveSecrets(
        existing: channel, draft: draft, secrets: PushChannelSecrets(telegramBotToken: "partial")))
    draft.kind = .ntfy
    #expect(
      !PushChannelEditorSheet.canPreserveSecrets(
        existing: channel, draft: draft, secrets: PushChannelSecrets()))

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-settings")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let profile = makeProfile(name: "Example", host: "example.invalid")
    let operations = KeychainOperations(
      copyMatching: { _, _ in errSecAuthFailed }, update: { _, _ in errSecAuthFailed },
      add: { _, _ in errSecSuccess }, delete: { _ in errSecSuccess })
    let store = KeychainCredentialStore(operations: operations)
    try PurePTStore(userDefaults: defaults, credentialStore: store).saveProfiles([profile])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: store)
    #expect(state.hasFailedCredentialLoad(for: profile.id))
    var edited = profile
    edited.password = "entered"
    edited.name = "Renamed"
    let prepared = ServerProfileDraftPolicy.syncExternalPaths(
      into: edited, from: state.profiles.first, originalPassword: profile.password)
    #expect(state.updateProfile(prepared, explicitlyReplacePassword: true) == .saved)
    #expect(state.profiles.first?.password == "entered")
    #expect(state.profiles.first?.name == "Renamed")
    #expect(!state.hasFailedCredentialLoad(for: profile.id))
  }

  @Test("A slow delivery cannot re-suspend a recovered or deleted push channel")
  @MainActor
  func pushRecoveryDuringDelivery() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-slow")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let gate = BoundedRequestGate(operation: "healthy push")
    let healthy = PushChannelConfig(name: "Healthy")
    let removed = PushChannelConfig(name: "Removed")
    let repaired = PushChannelConfig(name: "Repaired")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let store = InMemoryCredentialStore(forcedLoadErrorsByKey: [
      removed.id.uuidString: denied, repaired.id.uuidString: denied,
    ])
    let transport = Issue380CountingPushTransport(gate: gate)
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false, pushSecretStore: store,
      pushTransport: transport)
    let secrets = PushChannelSecrets(barkDeviceKey: "sample")
    try state.savePushChannel(healthy, secrets: secrets)
    state.pushNotificationSettings = PushNotificationSettings(
      isEnabled: true, channels: [healthy, removed, repaired])
    let event = PushNotificationEvent(
      eventType: .downloadCompleted, severity: .info, serverID: UUID(), serverName: "Local",
      torrentName: "Test", title: "Done", subtitle: "Local", body: "Completed")
    state.enqueuePushEvents([event])
    state.enqueuePushEvents([event])
    do {
      try await gate.waitUntilEntered()
      try await gate.waitForPendingReleaseWaiterCount(2, timeout: .seconds(15))
      #expect(state.pushCredentialFailures.count == 2)
      try state.deletePushChannel(id: removed.id)
      try state.replacePushChannel(repaired, secrets: secrets)
    } catch {
      await gate.release()
      throw error
    }
    await gate.release()
    await state.waitForPendingPushDeliveriesForTesting()
    #expect(state.pushCredentialFailures.isEmpty)
    #expect(state.pushTestResultsByChannelID[removed.id] == nil)
    #expect(transport.urls().count == 2)
  }

  @Test("A first denial in RSS settings leaves no automatic URL write to replay")
  @MainActor
  func firstRSSDenial() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-first-rss")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let feed = RSSFeed(name: "Old", redactedURLPreview: "https://old.example/rss")
    let other = RSSFeed(name: "Other", redactedURLPreview: "https://other.example/rss")
    let credentials = InMemoryCredentialStore(
      initialPasswords: [feed.id: feed.redactedURLPreview],
      forcedLoadErrorsByProfileID: [
        feed.id: KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled)
      ])
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false, rssCredentialStore: credentials,
      rssFileURL: file)
    await state.waitForInitialRSSLoad()
    state.rssFeeds = [feed, other]
    var draft = RSSSettingsURLDraft()
    draft.text = "https://new.example/rss"
    let accepted = draft.save(feed, in: state)
    #expect(!accepted)
    #expect(draft.text == "https://new.example/rss")
    #expect(state.rssCredentialFailures[feed.id]?.kind == .cancelled)
    #expect(!state.hasPendingRSSURLReplacement(for: feed.id))
    #expect(state.saveRSSFeed(other, rawURL: nil))
    try state.flushRSSFeeds()
    credentials.setForcedLoadError(nil, for: feed.id)
    #expect(state.retryRSSFeedCredentialAccess(for: feed.id))
    try state.flushRSSFeeds()
    #expect(credentials.snapshot()[feed.id] == feed.redactedURLPreview)
  }

  @Test("An inaccessible saved password still requires endpoint confirmation")
  func confirmUnreadablePassword() {
    var old = makeProfile(name: "Original", host: "old.example")
    old.useHTTPS = true
    var draft = old
    draft.host = "new.example"
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: draft, saved: old, keepingUnreadablePassword: true)
        == .hostChanged(oldHost: old.host, newHost: draft.host))
    #expect(ServerProfileDraftPolicy.credentialConfirmationReason(draft: draft, saved: old) == nil)
    draft = old
    draft.useHTTPS = false
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: draft, saved: old, keepingUnreadablePassword: true)
        == .downgradedToPlaintextHTTP(host: old.host))
    draft = old
    draft.name = "Renamed"
    #expect(
      ServerProfileDraftPolicy.credentialConfirmationReason(
        draft: draft, saved: old, keepingUnreadablePassword: true) == nil)
  }

  @Test(
    "Discarded server drafts cannot retry an unreadable password placeholder",
    arguments: [true, false])
  @MainActor
  func discardedServerDraft(onboarding: Bool) throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-discarded-server")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let old = makeProfile(name: "Original", host: "old.example")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: "original"], forcedSaveError: denied,
      forcedLoadErrorsByProfileID: [old.id: denied])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([old])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: credentials)
    var draft = old
    if onboarding {
      draft.host = "new.example"
      draft.password = "new"
      let status = state.applyOnboardingServerProfile(draft, isRemote: true)
      #expect(status.isFailure)
      guard case .notApplied = status else {
        Issue.record("Onboarding would advance with the previous server")
        return
      }
    } else {
      draft.host = "new.example"
      #expect(state.updateProfile(draft, clearStoredPasswordIfEmpty: true).isFailure)
    }
    #expect(state.profiles.first == old)
    #expect(!state.hasPendingCredentialSave(for: old.id))
    credentials.setForcedSaveError(nil)
    credentials.setForcedLoadError(nil, for: old.id)
    if onboarding {
      state.persistProfiles()
    } else {
      #expect(state.updateProfile(draft) == .skippedUnchangedDueToLoadFailure)
    }
    #expect(credentials.snapshot()[old.id] == "original")
    #expect(state.retryServerCredentialAccess(for: old.id))
    #expect(state.profiles.first?.password == "original")
  }

  @Test("Keeping a password on a new endpoint supersedes a pending same-server clear")
  @MainActor
  func keepPasswordAfterPendingClear() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-pending-clear")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let old = makeProfile(name: "Original", host: "old.example")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: "original"], forcedSaveError: denied,
      forcedLoadErrorsByProfileID: [old.id: denied])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([old])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: credentials)
    #expect(state.updateProfile(old, clearStoredPasswordIfEmpty: true).isFailure)
    #expect(state.hasPendingCredentialSave(for: old.id))
    credentials.setForcedSaveError(nil)
    var draft = old
    draft.host = "new.example"
    #expect(state.updateProfile(draft) == .skippedUnchangedDueToLoadFailure)
    #expect(!state.hasPendingCredentialSave(for: old.id))
    state.persistProfiles()
    #expect(credentials.snapshot()[old.id] == "original")
  }

  @Test("Onboarding cannot redirect a recovered password to another host or to HTTP")
  @MainActor
  func unreadableOnboardingEndpoint() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-onboarding-host")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    var old = makeProfile(name: "Original", host: "old.example")
    old.useHTTPS = true
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: "original"],
      forcedLoadErrorsByProfileID: [
        old.id: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      ])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([old])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: credentials)
    var draft = old
    draft.id = UUID()
    draft.host = "new.example"
    #expect(state.applyOnboardingServerProfile(draft, isRemote: true).isFailure)
    #expect(state.selectedProfile == old)
    draft.host = old.host
    draft.useHTTPS = false
    #expect(state.applyOnboardingServerProfile(draft, isRemote: true).isFailure)
    #expect(state.selectedProfile == old)
    credentials.setForcedLoadError(nil, for: old.id)
    #expect(state.retryServerCredentialAccess(for: old.id))
    #expect(state.selectedProfile.matchesEndpoint(of: old))
    #expect(state.selectedProfile.password == "original")
  }

  @Test("Rejected onboarding saves leave the current selection intact")
  @MainActor
  func discardedOnboardingSelection() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "issue380-onboarding-selection")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let old = makeProfile(name: "Original", host: "old.example")
    let local = ServerProfile.defaultLocal
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: "original"], forcedSaveError: denied,
      forcedLoadErrorsByProfileID: [old.id: denied])
    try PurePTStore(userDefaults: defaults, credentialStore: credentials).saveProfiles([local, old])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: credentials)
    #expect(state.selectedProfileID == local.id)
    var draft = old
    draft.id = UUID()
    draft.password = "new"
    let status = state.applyOnboardingServerProfile(draft, isRemote: true)
    guard case .notApplied = status else {
      Issue.record("Onboarding would advance without installing the draft")
      return
    }
    #expect(state.selectedProfileID == local.id)
    #expect(state.profiles.last == old)
    credentials.setForcedSaveError(nil)
    #expect(state.applyOnboardingServerProfile(draft, isRemote: true) == .saved)
    #expect(state.selectedProfileID == old.id)
    #expect(state.selectedProfile.password == "new")

    // An ordinary failed write with the draft installed still allows offline setup.
    credentials.setForcedSaveError(denied)
    draft.password = "later"
    let pending = state.applyOnboardingServerProfile(draft, isRemote: true)
    guard case .failed = pending else {
      Issue.record("Expected a retryable save failure")
      return
    }
    #expect(state.selectedProfile.password == "later")
    #expect(state.hasPendingCredentialSave(for: old.id))
  }

  @Test("Recovery does not migrate another profile or retarget a failed clear")
  @MainActor
  func isolatedServerRecovery() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-migration")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let old = makeProfile(name: "Original", host: "old.example")
    var legacy = makeProfile(name: "Legacy", host: "legacy.example")
    legacy.password = "legacy"
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: "original"], forcedSaveError: denied,
      forcedLoadErrorsByProfileID: [old.id: denied])
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    try store.saveProfiles([old, legacy], pendingMigrationIDs: [legacy.id])
    let state = AppState(
      transport: Issue380RecordingRPCTransport(), userDefaults: defaults, autoStartPolling: false,
      credentialStore: credentials)
    #expect(state.pendingCredentialMigrationIDs == [legacy.id])
    var changed = old
    changed.host = "new.example"
    #expect(state.updateProfile(changed, clearStoredPasswordIfEmpty: true).isFailure)
    #expect(state.profiles.first?.host == old.host)
    credentials.setForcedSaveError(nil)
    credentials.setForcedLoadError(nil, for: old.id)
    #expect(state.retryServerCredentialAccess(for: old.id))
    #expect(state.profiles.first?.host == old.host)
    #expect(state.pendingCredentialMigrationIDs == [legacy.id])
    #expect(credentials.snapshot()[legacy.id] == nil)
  }

  @Test("A denied writer cannot block another feed's replacement", arguments: [true, false])
  @MainActor
  func deniedSiblingRSSWrite(denyRead: Bool) async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-writer")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let old = RSSFeed(
      name: "Original", redactedURLPreview: "https://old.example/rss",
      seenItemKeys: ["seen"], hasCompletedInitialBaseline: true)
    let sibling = RSSFeed(name: "Sibling", redactedURLPreview: "https://other.example/rss")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [old.id: old.redactedURLPreview, sibling.id: sibling.redactedURLPreview],
      forcedLoadErrorsByProfileID: [sibling.id: denied])
    try JSONEncoder().encode([old, sibling]).write(to: file)
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false,
      rssCredentialStore: credentials, rssFileURL: file)
    await state.waitForInitialRSSLoad()
    #expect(!state.retryRSSFeedCredentialAccess(for: sibling.id))
    try state.flushRSSFeeds()
    state.rssFeedStore.setBeforeWriteHookForTesting {
      if denyRead {
        credentials.setForcedLoadError(denied, for: old.id)
      } else {
        credentials.setForcedSaveError(denied)
      }
    }
    let edit = "https://edited.example/rss"
    #expect(state.saveRSSFeed(old, rawURL: edit))
    #expect(throws: denied) { try state.flushRSSFeeds() }
    state.rssFeedStore.setBeforeWriteHookForTesting(nil)
    credentials.setForcedSaveError(nil)
    let recovery = "https://recovered.example/rss"
    #expect(state.saveRSSFeed(sibling, rawURL: recovery))
    #expect(throws: denied) { try state.flushRSSFeeds() }
    #expect(state.hasPendingRSSURLReplacement(for: old.id))
    #expect(!state.hasPendingRSSURLReplacement(for: sibling.id))
    #expect(state.rssCredentialFailures[sibling.id] == nil)
    #expect(credentials.snapshot()[old.id] == old.redactedURLPreview)
    #expect(credentials.snapshot()[sibling.id] == recovery)
    let saved = state.rssFeedStore.loadFeeds()
    #expect(saved.first == old)
    #expect(saved.last?.redactedURLPreview == recovery)
    #expect(saved.last?.hasCompletedInitialBaseline == false)
    var renamed = try #require(saved.last)
    renamed.name = "Renamed"
    #expect(state.saveRSSFeed(renamed, rawURL: nil))
    #expect(throws: denied) { try state.flushRSSFeeds() }
    #expect(state.rssFeedStore.loadFeeds().last?.name == "Renamed")
    credentials.setForcedLoadError(nil, for: old.id)
    #expect(state.retryRSSFeedSave())
    try state.flushRSSFeeds()
    #expect(credentials.snapshot()[old.id] == edit)
    #expect(state.rssFeedStore.loadFeeds().first?.redactedURLPreview == edit)
    #expect(!state.hasPendingRSSSave)
  }

  @Test(
    "Denied URL writes preserve distinct durable rows and legacy feeds", arguments: [true, false])
  func deniedRSSArchiveRows(legacy: Bool) throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-archive-rows")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("feeds.json")
    let first = RSSFeed(name: "Original", redactedURLPreview: "https://old.example/rss")
    var second = first
    second.name = "Second"
    second.seenItemKeys = ["previous"]
    second.hasCompletedInitialBaseline = true
    let rows = [first, second]
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(
      initialPasswords: [first.id: first.redactedURLPreview], forcedSaveError: denied)
    let key = "PurePT.rssFeeds"
    let store = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: key, credentialStore: credentials, fileURL: file)
    if legacy {
      // A non-directory at the parent path prevents the initial migration.
      try Data().write(to: directory)
      defaults.set(try JSONEncoder().encode(rows), forKey: key)
      #expect(store.loadFeeds() == rows)
      #expect(defaults.data(forKey: key) != nil)
      try FileManager.default.removeItem(at: directory)
    } else {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try JSONEncoder().encode(rows).write(to: file)
    }
    var draft = first
    draft.redactedURLPreview = "https://new.example/rss"
    let change = RSSFeedStore.URLChange(replacement: draft.redactedURLPreview)
    try store.enqueueSaveFeeds([draft, second], urlChanges: [first.id: change])
    #expect(throws: denied) { try store.flush() }
    #expect(!change.isCommitted)
    #expect(store.loadFeeds() == rows)
    #expect(credentials.snapshot()[first.id] == first.redactedURLPreview)
  }

  @Test("A coalesced new URL cannot publish its row before its credential")
  func coalescedRSSRecovery() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-coalesced")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let added = RSSFeed(name: "New", redactedURLPreview: "https://new.example/rss")
    let sibling = RSSFeed(name: "Recovered", redactedURLPreview: "https://other.example/rss")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled)
    let credentials = InMemoryCredentialStore(forcedLoadErrorsByProfileID: [added.id: denied])
    let store = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credentials, fileURL: file)
    let pending = RSSFeedStore.URLChange(replacement: added.redactedURLPreview)
    let recovery = RSSFeedStore.URLChange(
      replacement: sibling.redactedURLPreview, isExplicitReplacement: true)
    try store.enqueueSaveFeeds(
      [added, sibling], urlChanges: [added.id: pending, sibling.id: recovery])
    #expect(throws: denied) { try store.flush() }
    #expect(!pending.isCommitted)
    #expect(recovery.isCommitted)
    #expect(store.loadFeeds() == [sibling])
    #expect(credentials.snapshot()[sibling.id] == sibling.redactedURLPreview)
  }

  @Test("Denied cleanup cannot block recovery of another file-backed feed")
  func independentRSSRecovery() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-cleanup")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let credentials = InMemoryCredentialStore(forcedDeleteError: denied)
    let store = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credentials, fileURL: file)
    let feed = RSSFeed(name: "Recovered", redactedURLPreview: "https://new.example/rss")
    let cleanup = RSSFeedStore.URLChange(replacement: nil)
    let change = RSSFeedStore.URLChange(
      replacement: feed.redactedURLPreview, isExplicitReplacement: true)
    try store.enqueueSaveFeeds([feed], urlChanges: [UUID(): cleanup, feed.id: change])
    #expect(throws: denied) { try store.flush() }
    #expect(!cleanup.isCommitted)
    #expect(change.isCommitted)
    #expect(credentials.snapshot()[feed.id] == feed.redactedURLPreview)
    #expect(store.loadFeeds().first?.redactedURLPreview == feed.redactedURLPreview)
  }

  @Test("A cancelled file-backed URL replacement cannot retry on a sibling save")
  @MainActor
  func cancelledRSSReplacement() async throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-file")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let feed = RSSFeed(
      name: "Old", redactedURLPreview: "https://old.example/rss",
      seenItemKeys: ["seen"], hasCompletedInitialBaseline: true)
    var sibling = RSSFeed(name: "Sibling", redactedURLPreview: "https://other.example/rss")
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let store = InMemoryCredentialStore(
      initialPasswords: [feed.id: feed.redactedURLPreview],
      forcedLoadErrorsByProfileID: [feed.id: denied])
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false, rssCredentialStore: store, rssFileURL: file)
    await state.waitForInitialRSSLoad()
    state.rssFeeds = [feed, sibling]
    #expect(!state.retryRSSFeedCredentialAccess(for: feed.id))
    try state.flushRSSFeeds()
    store.setForcedSaveError(KeychainCredentialStoreError.unexpectedStatus(errSecUserCanceled))
    #expect(state.saveRSSFeed(feed, rawURL: "https://new.example/rss"))
    #expect(state.rssCredentialFailures[feed.id] != nil)
    #expect(throws: (any Error).self) { try state.flushRSSFeeds() }
    #expect(state.rssCredentialFailures[feed.id] != nil)
    store.setForcedSaveError(nil)
    sibling.name = "Renamed"
    #expect(state.saveRSSFeed(sibling, rawURL: nil))
    try state.flushRSSFeeds()
    #expect(store.snapshot()[feed.id] == feed.redactedURLPreview)
    let saved = state.rssFeedStore.loadFeeds()
    #expect(saved.first?.redactedURLPreview == feed.redactedURLPreview)
    #expect(saved.first?.seenItemKeys == ["seen"])
    #expect(saved.last?.name == "Renamed")
    #expect(state.saveRSSFeed(state.rssFeeds[0], rawURL: "https://new.example/rss"))
    try state.flushRSSFeeds()
    #expect(state.rssCredentialFailures[feed.id] == nil)
    #expect(state.rssFeedStore.loadFeeds().first?.hasCompletedInitialBaseline == false)
    #expect(store.snapshot()[feed.id] == "https://new.example/rss")
  }

  @Test("Missing required secrets cannot resolve recovery and editor reads update suspension")
  @MainActor
  func missingSecrets() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue380-missing")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let store = InMemoryCredentialStore(forcedLoadError: denied)
    let state = AppState(
      userDefaults: defaults, autoStartPolling: false, rssCredentialStore: store,
      pushSecretStore: store)
    let feed = RSSFeed(name: "RSS", redactedURLPreview: "https://feed.example/rss")
    let channel = PushChannelConfig(name: "Push")
    state.rssFeeds = [feed]
    state.pushNotificationSettings = PushNotificationSettings(isEnabled: true, channels: [channel])
    #expect(!state.retryRSSFeedCredentialAccess(for: feed.id))
    #expect(throws: (any Error).self) { try state.loadPushChannelSecrets(for: channel.id) }
    #expect(state.pushCredentialFailures[channel.id]?.kind == .denied)
    store.setForcedLoadError(nil)
    #expect(!state.retryRSSFeedCredentialAccess(for: feed.id))
    #expect(!state.retryPushChannelCredentialAccess(for: channel.id))
    #expect(state.keychainRecoveryIssueCount == 2)
    let secrets = PushChannelSecrets(barkDeviceKey: "example")
    let json = try #require(String(data: JSONEncoder().encode(secrets), encoding: .utf8))
    try store.saveSecret(json, forKey: channel.id.uuidString)
    _ = try state.loadPushChannelSecrets(for: channel.id)
    #expect(state.pushCredentialFailures[channel.id] == nil)
    state.isKeychainRecoverySheetPresented = true
    #expect(state.isAnyModalSheetPresented)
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

  @Test("Manual Fleet refresh skips Keychain-blocked servers and resumes after retry")
  @MainActor
  func manualFleetRefreshExcludesCredentialBlockedServers() async throws {
    @MainActor
    final class NoopUpdater: InAppUpdating {
      let isActive = true
      let canCheckForUpdates = true
      var automaticallyChecksForUpdates = false
      var updateCheckInterval: TimeInterval = 0
      var lastUpdateCheckDate: Date?
      var onStateChange: (@MainActor () -> Void)?
      func startIfNeeded() -> Bool { true }
      func checkForUpdates() {}
      func checkForUpdatesInBackground() {}
    }

    actor HostRecordingTransport: RPCTransport {
      private var recorded: [(host: String, authorization: String?)] = []
      private var gateByHost: [String: BoundedRequestGate] = [:]

      func setGate(_ gate: BoundedRequestGate?, for host: String) {
        gateByHost[host] = gate
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let host = request.url?.host ?? ""
        recorded.append((host, request.value(forHTTPHeaderField: "Authorization")))
        if let gate = gateByHost[host] {
          try await gate.enterAndWait()
        }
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
        let body = request.httpBody ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let method = json["method"] as? String ?? ""
        let payload: [String: Any]
        switch method {
        case "session-get":
          payload = [
            "result": "success",
            "arguments": [
              "version": "4.0.6",
              "rpc-version": 17,
              "download-dir": "/downloads",
              "dht-enabled": false,
              "pex-enabled": false,
              "lpd-enabled": false,
            ],
          ]
        case "session-stats":
          payload = [
            "result": "success",
            "arguments": [
              "activeTorrentCount": 0,
              "downloadSpeed": 0,
              "pausedTorrentCount": 0,
              "torrentCount": 0,
              "uploadSpeed": 0,
            ],
          ]
        default:
          payload = ["result": "success", "arguments": ["torrents": []]]
        }
        return (try JSONSerialization.data(withJSONObject: payload), response)
      }

      func requestCount(for host: String) -> Int {
        recorded.filter { $0.host == host }.count
      }

      func authorizations(for host: String) -> [String?] {
        recorded.filter { $0.host == host }.map(\.authorization)
      }
    }

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("issue426-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "issue426-fleet-refresh")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let profileA = makeProfile(name: "Healthy A", host: "127.0.0.1")
    let profileB = makeProfile(name: "Blocked B", host: "127.0.0.2")
    let profileC = makeProfile(name: "Healthy C", host: "127.0.0.3")
    let initialStore = PurePTStore(
      userDefaults: defaults,
      credentialStore: InMemoryCredentialStore()
    )
    try initialStore.saveProfiles([profileA, profileB, profileC])
    initialStore.setSelectedProfileID(profileA.id)
    defaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)
    defaults.set(false, forKey: AppState.Keys.autoCheckForUpdates)

    let credentials = InMemoryCredentialStore(
      initialPasswords: [
        profileA.id: "secret-a",
        profileB.id: "secret-b",
        profileC.id: "secret-c",
      ],
      forcedLoadErrorsByProfileID: [
        profileB.id: KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      ]
    )
    let transport = HostRecordingTransport()
    let fleetMonitor = FleetMonitor(
      transport: transport,
      requestTimeout: 2.0,
      sleepHandler: { _ in try await Task.sleep(for: .seconds(60)) }
    )
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: true,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: credentials,
      rssCredentialStore: InMemoryCredentialStore(),
      rssFileURL: tempDir.appendingPathComponent("rss-feeds-v1.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: NoopUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      fleetMonitor: fleetMonitor
    )
    defer { state.stopPolling() }
    #expect(state.serverCredentialFailures[profileB.id]?.kind == .denied)

    state.reconcileFleetMonitor()
    let cachedBeforeRefresh = await state.cachedFleetSnapshotsForTesting()
    #expect(cachedBeforeRefresh[profileB.id] == nil)
    #expect(cachedBeforeRefresh[profileC.id] != nil)

    await state.refreshFleetNow()
    #expect(await transport.requestCount(for: profileA.host) > 0)
    #expect(await transport.requestCount(for: profileC.host) > 0)
    #expect(await transport.requestCount(for: profileB.host) == 0)
    #expect(state.backgroundFleetSnapshots[profileB.id] == nil)
    #expect(state.backgroundFleetSnapshots[profileC.id]?.isConnected == true)

    await state.enforceFleetPTSafeMode(for: profileB.id)
    #expect(await transport.requestCount(for: profileB.host) == 0)

    // A restore hold still blocks B even after credentials recover.
    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [profileB.id])
    credentials.setForcedLoadError(nil, for: profileB.id)
    #expect(state.retryServerCredentialAccess(for: profileB.id))
    #expect(state.serverCredentialFailures[profileB.id] == nil)
    state.reconcileFleetMonitor()
    let cachedWhileHeld = await state.cachedFleetSnapshotsForTesting()
    #expect(cachedWhileHeld[profileB.id] == nil)
    await state.refreshFleetNow()
    #expect(await transport.requestCount(for: profileB.host) == 0)
    #expect(state.backgroundFleetSnapshots[profileB.id] == nil)

    // Clearing the restore hold lets B resume with its loaded password.

    state.restoreSafetyHold = RestoreSafetyHoldState()
    state.reconcileFleetMonitor()
    let cachedAfterUnblock = await state.cachedFleetSnapshotsForTesting()
    #expect(cachedAfterUnblock[profileB.id] != nil)
    await state.refreshFleetNow()
    let expectedAuthB = "Basic \(Data("admin:secret-b".utf8).base64EncodedString())"
    #expect(await transport.requestCount(for: profileB.host) > 0)
    let authsB = await transport.authorizations(for: profileB.host)
    #expect(!authsB.isEmpty)
    #expect(authsB.allSatisfy { $0 == expectedAuthB })
    #expect(state.backgroundFleetSnapshots[profileB.id]?.isConnected == true)

    // Mid-flight credential failure drops the in-flight snapshot update instead of caching it.
    await state.setFleetPausedInBackgroundForTesting(true)
    let gate = BoundedRequestGate(operation: "in-flight fleet refresh for C")
    await transport.setGate(gate, for: profileC.host)
    let refreshTask = Task { @MainActor in
      await state.refreshFleetNow()
    }
    try await gate.waitUntilEntered()
    state.serverCredentialFailures[profileC.id] = KeychainAccessFailure(
      kind: .denied,
      status: errSecAuthFailed,
      redactedMessage: "Keychain access denied."
    )
    await gate.release()
    await refreshTask.value
    await transport.setGate(nil, for: profileC.host)
    #expect(state.backgroundFleetSnapshots[profileC.id] == nil)
  }
}
