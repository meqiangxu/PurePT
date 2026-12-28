import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("PurePTMobile Foundation Shell")
struct PurePTMobileTests {
  @Test("PurePTCore resources resolve inside the iOS app bundle")
  func testCoreResourceLookupOnIOS() async {
    let status = MobileCoreResourceStatus.checkLive()
    #expect(status.catalogFound)
    #expect(status.trackerDictionaryFound)
    #expect(status.trackerErrorEntryCount > 0)
    #expect(status.allResourcesAvailable)

    let english = L10n.withLanguageMode(.english) { L10n.string("PT Safe") }
    let spanish = L10n.withLanguageMode(.spanish) { L10n.string("PT Safe") }
    let chinese = L10n.withLanguageMode(.simplifiedChinese) { L10n.string("PT Safe") }
    #expect(english == "PT Safe")
    #expect(spanish == "PT Seguro")
    #expect(chinese == "PT 合规保护")
  }

  @Test("Transfer setup, search, and recovery use the shared mobile catalog")
  func testTransferBrowserLocalization() {
    let keys = [
      "Transfers", "Add Server", "Review Server", "Server Attention Required",
      "Search name, tracker, label, or error", "No Transfers", "No Matching Transfers",
      "Clear Filters", "Unable to Load Transfers", "Stale", "Retry", "Last updated %@",
      "Retrying in %lld s",
      "No transfers match the active filter or search (%lld total on server).",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          #expect(L10n.string(key) != key)
        }
        let count = L10n.format(
          "No transfers match the active filter or search (%lld total on server).", 42)
        #expect(count.contains("42"))
        #expect(L10n.format("Retrying in %lld s", 15).contains("15"))
        #expect(L10n.format("Last updated %@", "12:30").contains("12:30"))
      }
    }
  }

  @Test("Stubbed backend probe succeeds without real credentials")
  @MainActor
  func testStubBackendProbeSucceeds() async {
    let suiteName = "com.purept.ios.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let stubBackend = StubTorrentBackend()
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let env = MobileAppEnvironment.stub(backend: stubBackend, store: store)
    let model = MobileShellModel(environment: env)

    #expect(model.usesStubBackend)
    #expect(model.resourceStatus.allResourcesAvailable)

    await model.runBackendProbe()

    #expect(await stubBackend.getSessionCallCount == 1)
    #expect(await stubBackend.getSessionStatsCallCount == 1)

    guard case .succeeded(let summary) = model.probeState else {
      Issue.record("Expected succeeded probe state, got \(model.probeState)")
      return
    }
    #expect(summary.isPTSafe)
    #expect(summary.usedStubBackend)
    #expect(summary.activeTorrentCount == 1)
    #expect(summary.daemonVersion.contains("Stub"))
  }

  @Test("Failed backend probe redacts sensitive passkeys before surfacing")
  @MainActor
  func testStubBackendProbeRedactsErrors() async {
    struct LeakyError: LocalizedError, Sendable {
      var errorDescription: String? {
        "Failed connecting to https://tracker.example.org/announce?passkey=supersecret123"
      }
    }

    let stubBackend = StubTorrentBackend(forcedError: LeakyError())
    let env = MobileAppEnvironment.stub(backend: stubBackend)
    let model = MobileShellModel(environment: env)

    await model.runBackendProbe()

    guard case .failed(let message) = model.probeState else {
      Issue.record("Expected failed probe state, got \(model.probeState)")
      return
    }
    #expect(!message.contains("supersecret123"))
    #expect(message.contains("REDACTED"))
  }

  @Test("The shell probes the injected stub and stays offline in live mode")
  @MainActor
  func testShellStubVerification() async {
    var profile = StubTorrentBackend.defaultProfile
    profile.name = "Injected fixture"
    let backend = StubTorrentBackend(profile: profile, forcedError: URLError(.timedOut))
    let stub = MobileAppEnvironment.stub(backend: backend)
    let model = MobileShellModel(environment: stub)

    await model.runStubVerificationProbe()
    guard case .failed = model.probeState else {
      Issue.record("The shell ignored the injected failure")
      return
    }

    await backend.setForcedError(nil)
    await model.runStubVerificationProbe()
    guard case .succeeded(let summary) = model.probeState else {
      Issue.record("Expected the injected backend to recover")
      return
    }
    #expect(summary.serverName == profile.name)
    #expect(summary.usedStubBackend)

    let live = MobileAppEnvironment(
      store: stub.store,
      backendFactory: { _ in
        Issue.record("Stub verification must never request a live backend")
        return backend
      },
      resourceChecker: stub.resourceChecker,
      usesStubBackendByDefault: false
    )
    let liveModel = MobileShellModel(environment: live)
    await liveModel.runStubVerificationProbe()
    guard case .succeeded(let local) = liveModel.probeState else {
      Issue.record("Expected an offline verification probe")
      return
    }
    #expect(local.usedStubBackend)
  }

  @Test("Launch argument and environment variable activate stub backend mode")
  func testLiveEnvironmentDetectsStubFlags() {
    let argEnv = MobileAppEnvironment.live(
      processArguments: ["PurePTMobile", MobileAppEnvironment.stubBackendLaunchArgument],
      environment: [:]
    )
    #expect(argEnv.usesStubBackendByDefault)

    let envVarEnv = MobileAppEnvironment.live(
      processArguments: ["PurePTMobile"],
      environment: [MobileAppEnvironment.stubBackendEnvKey: "1"]
    )
    #expect(envVarEnv.usesStubBackendByDefault)

    let normalEnv = MobileAppEnvironment.live(
      processArguments: ["PurePTMobile"],
      environment: [:]
    )
    #expect(!normalEnv.usesStubBackendByDefault)
  }

  @Test("Platform adapter and build info satisfy iOS invariants")
  func testIOSPlatformInvariants() {
    #if os(iOS)
      #expect(CorePlatformAdapter.operatingSystemName == "iOS")
      #expect(CorePlatformAdapter.defaultLocalDownloadsPath == nil)
      #expect(KeychainCredentialStore.resolveDefaultAccessGroup(environment: [:]) == nil)
    #endif
    let version = PurePTBuildInfo.resolveVersion(
      bundleIdentifier: "com.purept.ios",
      infoDictionary: ["CFBundleShortVersionString": "1.0.0"]
    )
    #expect(version == "1.0.0")

    let customBundleVersion = MobileShellModel.resolveAppVersion(
      bundleIdentifier: "com.example.personal.purept.ios",
      infoDictionary: ["CFBundleShortVersionString": "1.0.0"]
    )
    #expect(customBundleVersion == "1.0.0")

    let invalidVersionFallback = MobileShellModel.resolveAppVersion(
      bundleIdentifier: "com.example.personal.purept.ios",
      infoDictionary: ["CFBundleShortVersionString": "invalid"]
    )
    #expect(invalidVersionFallback == PurePTBuildInfo.defaultVersion)
  }

  private final class MobileTestDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
      lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
      lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
      lock.withLock { values[key] = nil }
    }
  }

  private struct OfflineProber: LocalNetworkPermissionProbing {
    func checkLocalNetworkAccess(host: String, port: Int) async -> LocalNetworkAccessStatus {
      .allowed
    }
  }

  @Test("MobileShellModel adds, persists, preserves on failed edit, replaces, and removes server")
  @MainActor
  func testSingleServerLifecycleOnMobileShellModel() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))

    let unrelatedID = UUID()
    let credentials = InMemoryCredentialStore(initialPasswords: [unrelatedID: "unrelated-secret"])
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let stubBackend = StubTorrentBackend()
    let env = MobileAppEnvironment.stub(
      backend: stubBackend, store: store, localNetworkProber: OfflineProber())
    let model = MobileShellModel(environment: env)

    #expect(model.savedServer == nil)

    let addDraft = ServerEndpointDraft(
      name: "Stub NAS",
      engine: .transmission,
      host: "192.168.1.25",
      portText: "9091",
      basePath: "/transmission/rpc",
      username: "user",
      password: "initial-password"
    )
    guard case .success(let added) = await model.saveServer(draft: addDraft, mode: .add) else {
      Issue.record("Expected add server to succeed")
      return
    }
    let originalID = added.state.profile.id
    #expect(model.savedServer?.profile.id == originalID)
    #expect(credentials.snapshot()[originalID] == "initial-password")

    // Failed edit preserves working server and password.
    await stubBackend.setForcedError(URLError(.timedOut))
    var failedEdit = ServerEndpointDraft(editing: added.state.profile, hasStoredPassword: true)
    failedEdit.name = "Should Not Save"
    failedEdit.credentialMode = .replace
    failedEdit.password = "bad-new-password"
    guard
      case .failure(.connectionFailed(let diagnosis)) = await model.saveServer(
        draft: failedEdit,
        mode: .edit(existingID: originalID)
      )
    else {
      Issue.record("Expected failed edit with timeout diagnosis")
      return
    }
    #expect(diagnosis.kind == .timeout)
    #expect(model.savedServer?.profile.name == "Stub NAS")
    #expect(credentials.snapshot()[originalID] == "initial-password")

    // Relaunch restores saved server.
    await stubBackend.setForcedError(nil)
    let relaunched = MobileShellModel(environment: env)
    #expect(relaunched.savedServer?.profile.id == originalID)
    #expect(relaunched.savedServer?.profile.password == "initial-password")

    // Confirmed removal cleans up only the server's credential.
    #expect(relaunched.removeSavedServer(confirmedID: originalID))
    #expect(relaunched.savedServer == nil)
    #expect(credentials.snapshot()[originalID] == nil)
    #expect(credentials.snapshot()[unrelatedID] == "unrelated-secret")

    let next = try await relaunched.saveServer(draft: addDraft, mode: .add).get()
    #expect(!relaunched.removeSavedServer(confirmedID: originalID))
    #expect(relaunched.savedServer == next.state)
    #expect(credentials.snapshot()[next.state.profile.id] == "initial-password")
  }

  @Test("Test and Retry cannot send a newer password to a stale editor's host")
  @MainActor
  func testStaleDraftDoesNotProbeAnotherCredential() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let original = ServerProfile(name: "NAS", host: "old.local", username: "alice", password: "old")
    try store.upsertProfile(original, credentialUpdate: .set)
    let backend = StubTorrentBackend()
    let model = MobileShellModel(environment: .stub(backend: backend, store: store))
    let mode = SingleServerSaveMode.edit(existingID: original.id)
    let stale = ServerEndpointDraft(editing: original, hasStoredPassword: true)
    var updated = stale
    updated.host = "new.local"
    updated.credentialMode = .replace
    updated.password = "new"
    let current = try await model.saveServer(
      draft: updated, mode: mode, expectedProfile: original, verifyConnection: false
    ).get().state.profile
    let result = await model.testDraftConnection(stale, mode: mode, expectedProfile: original)
    guard case .failure(.persistenceFailed) = result else {
      Issue.record("Old editor used the current server credential")
      return
    }
    #expect(await backend.getSessionCallCount == 0)
    let valid = ServerEndpointDraft(editing: current, hasStoredPassword: true)
    _ = try await model.testDraftConnection(valid, mode: mode, expectedProfile: current).get()
    #expect(await backend.getSessionCallCount == 1)
  }

  @Test("The server editor distinguishes Keychain passwords from profile usernames")
  func testCredentialStorageFooter() {
    let cases: [(AppLanguageMode, String, String)] = [
      (
        .english, "Passwords stay in this device’s Keychain",
        "Usernames are saved with the server profile"
      ),
      (
        .spanish, "Las contraseñas solo se guardan en el Llavero",
        "Los nombres de usuario se guardan con el perfil"
      ),
      (.simplifiedChinese, "密码仅保存在此设备的钥匙串中", "用户名与服务器配置一起保存"),
    ]
    for (mode, passwords, usernames) in cases {
      let footer = L10n.withLanguageMode(mode) { ServerEditorPresentation.credentialStorageFooter }
      #expect(footer.contains(passwords))
      #expect(footer.contains(usernames))
    }
  }

  @Test("The recovery action matches the translated retry instruction")
  func testRetryActionTranslations() {
    for locale in ["es", "zh-Hans"] {
      let title = L10n.string("Retry Test", locale: locale)
      let instruction = L10n.string("Return to PurePT and tap Retry Test.", locale: locale)
      #expect(title != "Retry Test")
      #expect(instruction.localizedCaseInsensitiveContains(title))
    }
  }

  @Test("Saved connection retries wait for Keychain recovery")
  @MainActor
  func testRetryAfterCredentialLoadFailure() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let profile = ServerProfile(name: "Home", host: "nas.local", password: "stored")
    final class RecoveringStore: CredentialStoring, @unchecked Sendable {
      private let lock = NSLock()
      private var locked = true
      private let credentials = InMemoryCredentialStore()
      func unlock() { lock.withLock { locked = false } }
      func loadPassword(for profileID: UUID) throws -> String? {
        if lock.withLock({ locked }) { throw URLError(.cannotOpenFile) }
        return try credentials.loadPassword(for: profileID)
      }
      func savePassword(_ password: String, for profileID: UUID) throws {
        try credentials.savePassword(password, for: profileID)
      }
      func deletePassword(for profileID: UUID) throws {
        try credentials.deletePassword(for: profileID)
      }
    }
    let unavailable = RecoveringStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: unavailable)
    try store.upsertProfile(profile, credentialUpdate: .set)
    let backend = StubTorrentBackend()
    let model = MobileShellModel(environment: .stub(backend: backend, store: store))
    #expect(model.savedServer?.credentialLoadWarning != nil)
    await model.testSavedServerConnection()
    #expect(await backend.getSessionCallCount == 0)
    let editor = MobileShellModel(environment: .stub(backend: backend, store: store))
    let snapshot = try #require(editor.savedServer?.profile)
    var draft = ServerEndpointDraft(editing: snapshot, hasStoredPassword: true)
    draft.name = "Renamed"
    let locked = await editor.saveServer(
      draft: draft, mode: .edit(existingID: profile.id), expectedProfile: snapshot)
    guard case .failure(.persistenceFailed) = locked else {
      Issue.record("Cannot verify an edit while the password is unavailable")
      return
    }
    #expect(await backend.getSessionCallCount == 0)
    let otherEditor = MobileShellModel(environment: .stub(backend: backend, store: store))
    unavailable.unlock()
    await model.testSavedServerConnection()
    #expect(model.savedServer?.profile == profile)
    #expect(model.savedServer?.credentialLoadWarning == nil)
    #expect(await backend.getSessionCallCount == 1)

    let updated = try await editor.saveServer(
      draft: draft, mode: .edit(existingID: profile.id), expectedProfile: snapshot
    ).get()
    #expect(updated.state.profile.name == "Renamed")
    #expect(updated.state.profile.password == profile.password)

    var changed = updated.state.profile
    changed.host = "different.local"
    changed.password = "different-password"
    try store.upsertProfile(changed, credentialUpdate: .set)
    let mode = SingleServerSaveMode.edit(existingID: profile.id)
    let calls = await backend.getSessionCallCount
    let probe = await otherEditor.testDraftConnection(draft, mode: mode, expectedProfile: snapshot)
    let save = await otherEditor.saveServer(draft: draft, mode: mode, expectedProfile: snapshot)
    guard case .failure(.persistenceFailed) = probe, case .failure(.persistenceFailed) = save else {
      Issue.record("Recovered credentials must still belong to the editor's server")
      return
    }
    #expect(await backend.getSessionCallCount == calls)
  }

  @Test("Stale testSavedServerConnection completion does not overwrite state after removal")
  @MainActor
  func testStaleServerTestIgnoredAfterRemoval() async throws {
    final class GatedTransport: RPCTransport, @unchecked Sendable {
      private let lock = NSLock()
      private var pending: CheckedContinuation<(Data, URLResponse), Error>?
      private var enteredHandler: CheckedContinuation<Void, Never>?
      private var didEnter = false

      func waitForRequestEntry() async {
        await withCheckedContinuation { continuation in
          registerEntryWaiter(continuation)
        }
      }

      private func registerEntryWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if didEnter {
          lock.unlock()
          continuation.resume()
          return
        }
        enteredHandler = continuation
        lock.unlock()
      }

      func resumeWithTimeout() {
        lock.lock()
        let cont = pending
        pending = nil
        lock.unlock()
        cont?.resume(throwing: URLError(.timedOut))
      }

      func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
          store(continuation)
        }
      }

      private func store(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        lock.lock()
        didEnter = true
        pending = continuation
        let entry = enteredHandler
        enteredHandler = nil
        lock.unlock()
        entry?.resume()
      }
    }

    let defaults = try #require(MobileTestDefaults(suiteName: nil))

    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let profile = ServerProfile(
      name: "Live TR",
      host: "192.168.1.30",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    try? store.upsertProfile(profile, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)

    let transport = GatedTransport()
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { TorrentBackendFactory.makeBackend(profile: $0, transport: transport) },
      transportFactory: { _ in transport },
      localNetworkProber: OfflineProber(),
      resourceChecker: MobileCoreResourceStatus.checkLive,
      usesStubBackendByDefault: false
    )
    let model = MobileShellModel(environment: env)
    #expect(model.savedServer?.profile.id == profile.id)

    let entryTask = Task { await transport.waitForRequestEntry() }
    let testTask = Task { await model.testSavedServerConnection() }
    await entryTask.value

    #expect(model.removeSavedServer(confirmedID: profile.id))
    #expect(model.serverTestState == .idle)

    transport.resumeWithTimeout()
    await testTask.value

    #expect(model.savedServer == nil)
    #expect(model.serverTestState == .idle)
  }

  @Test(
    "MobileShellModel wires RemoteTransferBrowser across server save, scene activity, and removal")
  @MainActor
  func testShellModelWiresTransferBrowserLifecycle() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let stubBackend = StubTorrentBackend()
    let env = MobileAppEnvironment.stub(
      backend: stubBackend, store: store, localNetworkProber: OfflineProber())
    let model = MobileShellModel(environment: env)
    defer { model.transferBrowser.stopPolling() }

    model.handleSceneActivity(.inactive)
    #expect(model.transferBrowser.viewState == .noServer)

    let draft = ServerEndpointDraft(
      name: "Stub Server",
      engine: .transmission,
      host: "192.168.1.25",
      portText: "9091",
      basePath: "/transmission/rpc",
      username: "",
      password: ""
    )
    let saved = try await model.saveServer(draft: draft, mode: .add).get()
    #expect(model.transferBrowser.serverProfile?.id == saved.state.profile.id)

    await model.transferBrowser.refreshNow(forceFullSync: true)
    #expect(model.transferBrowser.viewState == .populated)
    #expect(model.transferBrowser.visibleRows.count == 1)

    #expect(model.removeSavedServer(confirmedID: saved.state.profile.id))
    #expect(model.transferBrowser.serverProfile == nil)
    #expect(model.transferBrowser.viewState == .noServer)
  }

  @Test(
    "MobileShellModel defers polling until active and surfaces credential warnings"
  )
  @MainActor
  func testShellModelDefersPollingAndSurfacesUnavailableConfig() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let profile = ServerProfile(name: "Saved NAS", host: "192.168.1.50", password: "secret")
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    try store.upsertProfile(profile, credentialUpdate: .set)
    let backend = StubTorrentBackend(profile: profile)
    let env = MobileAppEnvironment.stub(
      backend: backend, store: store, localNetworkProber: OfflineProber())

    // Init with persisted server must NOT fire network requests before scene becomes active.
    let model = MobileShellModel(environment: env)
    defer { model.transferBrowser.stopPolling() }
    await Task.yield()
    #expect(model.transferBrowser.sceneActivity == .inactive)
    #expect(model.transferBrowser.activePollingLoopCount == 0)
    #expect(await backend.getTorrentsCallCount == 0)

    // Activating the scene starts polling cleanly.
    model.handleSceneActivity(.active)
    #expect(model.transferBrowser.activePollingLoopCount == 1)

    // Keychain load error must surface `.configurationUnavailable` instead of `.noServer`.
    struct FailingCredentialStore: CredentialStoring {
      func loadPassword(for profileID: UUID) throws -> String? { throw URLError(.cannotOpenFile) }
      func savePassword(_ password: String, for profileID: UUID) throws {}
      func deletePassword(for profileID: UUID) throws {}
    }
    let brokenStore = PurePTStore(
      userDefaults: defaults, credentialStore: FailingCredentialStore())
    let brokenModel = MobileShellModel(
      environment: .stub(backend: backend, store: brokenStore, localNetworkProber: OfflineProber())
    )
    defer { brokenModel.transferBrowser.stopPolling() }
    guard case .configurationUnavailable = brokenModel.transferBrowser.viewState else {
      Issue.record(
        "Expected .configurationUnavailable, got \(brokenModel.transferBrowser.viewState)")
      return
    }
  }
}
