import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("PurePTMobile Foundation Shell")
struct PurePTMobileTests {
  // Drive the same purchase, revocation and restore paths as the live fleet UI.
  private static func fleetStoreClient() -> StubMobileProStoreClient {
    let purchase = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID, transactionID: 1, originalTransactionID: 1,
      purchaseDate: Date(timeIntervalSince1970: 1_750_000_000))
    return StubMobileProStoreClient(
      purchaseOutcome: .verified(purchase),
      entitlementResult: .revoked(purchase.revocationRecord()),
      restoreResult: .entitled(purchase))
  }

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

  @Test("Server labels redact URL secrets without rewriting the saved name")
  func testRedactedServerLabel() {
    let name = "https://nas.example/?passkey=private-value"
    let profile = ServerProfile(name: name, host: "nas.example")
    #expect(!profile.redactedDisplayName.contains("private-value"))
    #expect(profile.name == name)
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
    #expect(model.ptSafeAssessment.isVerified)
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

  @Test("MobileShellModel enforces PT Safe Mode, persists H&R overrides, and redacts summaries")
  @MainActor
  func testShellModelSafetyLifecycleAndRedaction() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let secretPassword = "synth_mobile_password_342"
    let passkey = "synth_mobile_passkey_342"
    let profile = ServerProfile(
      name: "Mobile NAS",
      host: "192.168.1.42",
      port: 9091,
      rpcPath: "/transmission/rpc",
      username: "mobileuser",
      password: secretPassword,
      engine: .transmission
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)

    let protectedTorrent = Torrent(
      id: TorrentID(String(repeating: "c", count: 40)),
      name: "protected-movie.mkv",
      status: .seed,
      percentDone: 1.0,
      totalSize: 1_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 0,
      uploadRatio: 0.2,
      uploadedEver: 200_000,
      downloadedEver: 1_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_735_000_000,
      trackerStats: [
        TrackerStat(
          id: 0,
          announce: "https://tracker.vip.example.org/announce?passkey=\(passkey)",
          scrape: "",
          host: "tracker.vip.example.org",
          tier: 0,
          lastAnnounceSucceeded: true,
          lastAnnounceResult: "OK",
          lastAnnounceTime: 0,
          lastAnnouncePeerCount: 3
        )
      ],
      isPrivate: true,
      sizeWhenDone: 1_000_000,
      secondsSeeding: 3_600
    )
    let unsafeBackend = StubTorrentBackend(
      profile: profile,
      sessionConfig: SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: true,
        pexEnabled: false,
        lpdEnabled: true
      ),
      torrents: [protectedTorrent]
    )
    let model = MobileShellModel(
      environment: .stub(backend: unsafeBackend, store: store, localNetworkProber: OfflineProber())
    )
    defer { model.transferBrowser.stopPolling() }

    // Never starts as verified before a live check
    #expect(!model.ptSafeAssessment.isVerified)
    #expect(model.ptSafeAssessment.isUnavailable)

    // Refresh without enforcing reports unsafe
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isUnsafe)
    #expect(!model.ptSafeAssessment.isVerified)

    // Enforce transitions to verified
    await model.enforcePTSafeModeNow()
    #expect(model.ptSafeAssessment.isVerified)

    // Per-tracker H&R override strips passkey URL and syncs to transfer browser
    #expect(
      model.upsertHitAndRunOverride(
        trackerHost: "https://tracker.vip.example.org/announce?passkey=\(passkey)",
        rule: HitAndRunRule(
          isEnabled: true,
          minimumSeedHours: 120,
          targetRatio: 1.5,
          conditionMode: .both
        )
      )
    )
    #expect(model.hitAndRunPolicy.trackerOverrides.count == 1)
    #expect(model.hitAndRunPolicy.trackerOverrides[0].trackerHost == "tracker.vip.example.org")

    await model.transferBrowser.refreshNow(forceFullSync: true)
    #expect(model.transferBrowser.filterCounts[.hitAndRun] == 1)
    #expect(model.transferBrowser.visibleRows.first?.hitAndRunEvaluation.isProtected == true)

    // Cross-process summary and diagnostics exclude credentials and passkeys
    let summary = try #require(model.makeCrossProcessServerSummary())
    let summaryJSON = String(data: try JSONEncoder().encode(summary), encoding: .utf8) ?? ""
    #expect(!summaryJSON.contains(secretPassword))
    #expect(!summaryJSON.contains(passkey))
    #expect(!summaryJSON.contains("mobileuser"))

    let diagnosticsText = model.sanitizedDiagnostics.formattedSummary
    #expect(!diagnosticsText.contains(secretPassword))
    #expect(!diagnosticsText.contains(passkey))
    #expect(!diagnosticsText.contains("192.168.1.42"))

    #expect(model.upsertHitAndRunOverride(trackerHost: "other.example", rule: .defaultPTRule))
    let otherID = try #require(model.hitAndRunPolicy.trackerOverrides.last?.id)
    #expect(
      !model.upsertHitAndRunOverride(
        trackerHost: "https://TRACKER.vip.example.org/announce", rule: .defaultPTRule,
        existingID: otherID))
    #expect(store.loadHitAndRunPolicy().trackerOverrides.last?.trackerHost == "other.example")

    await model.transferBrowser.refreshNow(forceFullSync: true)
    await unsafeBackend.clearSession()
    try await unsafeBackend.setSession(SessionUpdate(dhtEnabled: true))
    await model.transferBrowser.refreshNow()
    #expect(model.ptSafeAssessment.isUnavailable)
    #expect(model.makeCrossProcessServerSummary()?.isPTSafeVerified == false)
    await model.enforcePTSafeModeNow()
    #expect(model.ptSafeAssessment.isVerified)

    await unsafeBackend.setForcedError(URLError(.notConnectedToInternet))
    await model.transferBrowser.refreshNow()
    #expect(model.ptSafeAssessment.isUnavailable)
    #expect(model.makeCrossProcessServerSummary()?.isPTSafeVerified == false)
    await unsafeBackend.setForcedError(nil)
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isVerified)
    model.handleSceneActivity(.background)
    #expect(model.ptSafeAssessment.isUnavailable)

    // Free, Pro, and revokedPro guards match exactly
    let freeGuard = model.makeSafetyGuard(purchaseState: .free)
    let proGuard = model.makeSafetyGuard(purchaseState: .pro)
    let revokedGuard = model.makeSafetyGuard(purchaseState: .revokedPro)
    #expect(freeGuard.ptSafeModeEnabled == proGuard.ptSafeModeEnabled)
    #expect(proGuard.ptSafeModeEnabled == revokedGuard.ptSafeModeEnabled)
    #expect(freeGuard.hitAndRunPolicy == proGuard.hitAndRunPolicy)
    #expect(proGuard.hitAndRunPolicy == revokedGuard.hitAndRunPolicy)
  }

  @Test("Issue #342 safety strings resolve in Spanish and Simplified Chinese")
  func testSafetyLocalizationCoverage() {
    let keys = [
      "PT Safe Verified",
      "PT Safe Warning",
      "PT Safe Unavailable",
      "Enforce PT Safe Mode",
      "Re-check Safety",
      "Safety",
      "Per-Tracker H&R Rules",
      "Sanitized Diagnostics",
      "Copy Sanitized Diagnostics",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          #expect(L10n.string(key) != key)
        }
      }
    }
  }

  @Test(
    "Superseded PT Safe checks clear spinner flags and ignore stale completions",
    .timeLimit(.minutes(2)))
  @MainActor
  func testPTSafeGenerationSupersedingAndStaleTestRejection() async throws {
    actor Gate {
      private var waiters: [CheckedContinuation<Void, Never>] = []
      private let arrivals = AsyncStream<Int>.makeStream()
      private var entries = 0
      private var released = false

      func enterAndWait() async {
        guard !released else { return }
        entries += 1
        arrivals.continuation.yield(entries)
        await withCheckedContinuation { waiters.append($0) }
      }

      func waitForEntries(_ count: Int) async throws {
        if entries >= count { return }
        for await arrived in arrivals.stream where arrived >= count { return }
        releaseAll()
        throw CancellationError()
      }

      func releaseAll() {
        released = true
        arrivals.continuation.finish()
        for w in waiters { w.resume() }
        waiters.removeAll()
      }
    }

    actor GatedSessionBackend: TorrentBackend {
      nonisolated let engineKind: EngineKind = .transmission
      let gate: Gate
      let statsGate = Gate()
      private(set) var currentProfile: ServerProfile
      private(set) var currentProfileEpoch: UInt64 = 1
      private(set) var sessionSyncState = BackendSessionSyncState(sessionID: "s", rotationCount: 0)
      private var config: SessionConfig

      init(profile: ServerProfile, gate: Gate, config: SessionConfig) {
        self.currentProfile = profile
        self.gate = gate
        self.config = config
      }

      func setConfig(_ next: SessionConfig) { config = next }
      func updateProfile(_ newProfile: ServerProfile) {
        currentProfile = newProfile
        currentProfileEpoch &+= 1
      }
      func clearSession() {}
      func getSession() async throws -> SessionConfig {
        await gate.enterAndWait()
        return config
      }
      func getSession(timeout: TimeInterval) async throws -> SessionConfig {
        try await getSession()
      }
      func setSession(_ updates: SessionUpdate) async throws {
        config = SessionConfig(
          version: config.version,
          rpcVersion: config.rpcVersion,
          dhtEnabled: updates.dhtEnabled ?? config.dhtEnabled,
          pexEnabled: updates.pexEnabled ?? config.pexEnabled,
          lpdEnabled: updates.lpdEnabled ?? config.lpdEnabled
        )
      }
      func enforcePTSafeMode() async throws {
        try await setSession(.ptSafeMode)
      }
      func getSessionStats() async throws -> SessionStats { SessionStats() }
      func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
        await statsGate.enterAndWait()
        return SessionStats()
      }
      func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
        FleetPollTelemetry(stats: SessionStats(), summaries: [])
      }
      func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
        []
      }
      func portTest() async throws -> Bool { true }
      func getFreeSpace(path: String) async throws -> FreeSpaceResult {
        FreeSpaceResult(path: path, sizeBytes: 0)
      }
      func getTorrents(
        ids: [TorrentID]?, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
        includePieces: Bool
      ) async throws -> [Torrent] { [] }
      func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
        TorrentDeltaResponse(torrents: [], removedIDs: [])
      }
      func getTorrentDelta(
        target: TorrentQueryTarget, includeFiles: Bool, includeFileStats: Bool?, includePeers: Bool,
        includePieces: Bool
      ) async throws -> TorrentDeltaResponse { TorrentDeltaResponse(torrents: [], removedIDs: []) }
      func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] { [:] }
      func addTorrent(
        metainfoBase64: String, downloadDir: String?, paused: Bool, labels: [String],
        filesUnwanted: [Int], canSubmit: TorrentAddCheck?
      ) async throws -> AddTorrentResult {
        AddTorrentResult(
          id: TorrentID("a"), transmissionID: 1, name: "a", hashString: "a", isDuplicate: false
        )
      }
      func addTorrent(
        filenameOrMagnet: String, downloadDir: String?, paused: Bool, labels: [String],
        canSubmit: TorrentAddCheck?
      ) async throws -> AddTorrentResult {
        AddTorrentResult(
          id: TorrentID("a"), transmissionID: 1, name: "a", hashString: "a", isDuplicate: false
        )
      }
      func startTorrents(ids: [TorrentID]?) async throws {}
      func stopTorrents(ids: [TorrentID]?) async throws {}
      func verifyTorrents(ids: [TorrentID]) async throws {}
      func reannounceTorrents(ids: [TorrentID]) async throws {}
      func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
      func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
      func setFilesPriority(
        torrentID: TorrentID, fileIndices: [Int], priority: TorrentFilePriority
      ) async throws {}
      func setTorrentSeedingLimits(ids: [TorrentID], update: TorrentSeedingLimitsUpdate)
        async throws
      {}
      func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
      func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
      func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
      func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
      func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
      func updateTorrentTrackers(
        ids: [TorrentID], trackerList: String?, fallbackUpdate: TorrentTrackerUpdate,
        preferTrackerList: Bool
      ) async throws {}
    }

    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(name: "RaceNAS", host: "192.168.1.77", engine: .transmission)
    try store.upsertProfile(profile, credentialUpdate: .set)
    let gate = Gate()
    let backend = GatedSessionBackend(
      profile: profile,
      gate: gate,
      config: SessionConfig(
        version: "4.0.6", rpcVersion: 17, dhtEnabled: true, pexEnabled: false, lpdEnabled: false)
    )
    let model = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store,
        backendFactory: { _ in backend },
        localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive,
        usesStubBackendByDefault: true
      )
    )
    defer { model.transferBrowser.stopPolling() }

    let refreshTask = Task { await model.refreshPTSafeMode(enforceIfPolicyEnabled: false) }
    try await gate.waitForEntries(1)
    #expect(model.isCheckingPTSafeMode)

    // Superseding via enforce clears isCheckingPTSafeMode so neither spinner can stick true
    let enforceTask = Task { await model.enforcePTSafeModeNow() }
    try await gate.waitForEntries(2)
    #expect(!model.isCheckingPTSafeMode)
    #expect(model.isEnforcingPTSafeMode)

    // A failed list request must let the pending session request finish.
    model.transferBrowser.onRefreshFailure?()
    #expect(model.ptSafeAssessment.isUnavailable)
    #expect(model.isEnforcingPTSafeMode)

    await gate.releaseAll()
    await refreshTask.value
    await enforceTask.value
    #expect(!model.isCheckingPTSafeMode)
    #expect(!model.isEnforcingPTSafeMode)
    #expect(model.ptSafeAssessment.isVerified)

    // Disabling the policy while the daemon is still being queried cancels the pending write.
    let delayed = Gate()
    let otherBackend = GatedSessionBackend(
      profile: profile, gate: delayed,
      config: SessionConfig(version: "4.0.6", rpcVersion: 17, dhtEnabled: true))
    let other = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in otherBackend }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive, usesStubBackendByDefault: true))
    let pending = Task { await other.refreshPTSafeMode() }
    try await delayed.waitForEntries(1)
    other.setPTSafeModeEnabled(false)
    await delayed.releaseAll()
    await pending.value
    let stillUnsafe = try await otherBackend.getSession()
    #expect(stillUnsafe.dhtEnabled)
    #expect(!other.ptSafeAssessment.policyEnabled)

    // A save may complete after backgrounding, but its old safety result must not return.
    let saving = GatedSessionBackend(
      profile: profile, gate: gate,
      config: SessionConfig(
        version: "4.0.6", rpcVersion: 17, dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
    let editor = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in saving }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive, usesStubBackendByDefault: true))
    let draft = ServerEndpointDraft(editing: profile, hasStoredPassword: false)
    let save = Task {
      await editor.saveServer(draft: draft, mode: .edit(existingID: profile.id))
    }
    try await saving.statsGate.waitForEntries(1)
    editor.handleSceneActivity(.background)
    await saving.statsGate.releaseAll()
    let saved = try await save.value.get()
    #expect(saved.state.profile.id == profile.id)
    #expect(editor.ptSafeAssessment.isUnavailable)
    #expect(editor.makeCrossProcessServerSummary()?.isPTSafeVerified == false)

    // The connection test has read safe flags, but its stats request is still outstanding.
    let oldTest = Task { await model.testSavedServerConnection() }
    try await backend.statsGate.waitForEntries(1)
    await backend.setConfig(
      SessionConfig(version: "4.0.6", rpcVersion: 17, dhtEnabled: true))
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isUnsafe)
    await backend.statsGate.releaseAll()
    await oldTest.value
    #expect(model.ptSafeAssessment.isUnsafe)
    #expect(model.serverTestState == .idle)

    // A connection probe may finish after a newer combined poll has seen unsafe flags.
    let probing = GatedSessionBackend(
      profile: profile, gate: gate,
      config: SessionConfig(
        version: "4.0.6", rpcVersion: 17, dhtEnabled: false, pexEnabled: false, lpdEnabled: false))
    let fleet = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in probing }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive,
        proStoreClient: Self.fleetStoreClient(), usesStubBackendByDefault: true))
    await fleet.proEntitlement.purchase()
    #expect(fleet.switchToCombinedView())
    let pendingTest = Task { await fleet.testSavedServerConnection() }
    try await probing.statsGate.waitForEntries(1)
    try await probing.setSession(SessionUpdate(dhtEnabled: true))
    await fleet.fleetCoordinator.refreshAll()
    #expect(fleet.fleetCoordinator.hasUnsafeServer)
    await probing.statsGate.releaseAll()
    await pendingTest.value
    #expect(!fleet.ptSafeAssessment.isVerified)
    #expect(fleet.makeCrossProcessServerSummary()?.isPTSafeVerified == false)
    #expect(fleet.serverTestState == .idle)
    try await probing.setSession(SessionUpdate(dhtEnabled: false))
    await fleet.testSavedServerConnection()
    #expect(fleet.ptSafeAssessment.isVerified)
    fleet.fleetCoordinator.deactivate()

    // A second scene may revoke Pro while the add sheet is testing a new server.
    let second = ServerProfile(name: "Other NAS", host: "192.168.1.78")
    let probe = GatedSessionBackend(
      profile: second, gate: gate, config: try await backend.getSession())
    let multi = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in probe }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive,
        proStoreClient: Self.fleetStoreClient(), usesStubBackendByDefault: true))
    await multi.proEntitlement.purchase()
    let add = Task {
      await multi.saveServer(
        draft: ServerEndpointDraft(name: second.name, host: second.host), mode: .add)
    }
    try await probe.statsGate.waitForEntries(1)
    await multi.proEntitlement.refreshEntitlements()
    #expect(multi.purchaseState == .revokedPro)
    await probe.statsGate.releaseAll()
    let result = await add.value
    #expect(result == .failure(.proRequired))
    #expect(try store.loadStoredProfilesStrict().map(\.id) == [profile.id])
    #expect(multi.activeServerID == profile.id)

    // Selecting the target of an outstanding test must leave the test button usable.
    try store.upsertProfile(second, credentialUpdate: .set)
    store.setSelectedProfileID(profile.id)
    let switching = GatedSessionBackend(
      profile: second, gate: gate, config: try await backend.getSession())
    let shell = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in switching }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive, usesStubBackendByDefault: true))
    let test = Task { await shell.testServerConnection(id: second.id) }
    try await switching.statsGate.waitForEntries(1)
    #expect(shell.switchToServer(id: second.id))
    await switching.statsGate.releaseAll()
    await test.value
    #expect(shell.serverTestState != .testing)
    #expect(shell.ptSafeAssessment.isUnavailable)

    // An add verified in another window may finish after an explicit switch.
    let adding = GatedSessionBackend(
      profile: profile, gate: gate, config: try await backend.getSession())
    let windows = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in adding }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive,
        proStoreClient: Self.fleetStoreClient(), usesStubBackendByDefault: true))
    await windows.proEntitlement.purchase()
    let delayedAdd = Task {
      await windows.saveServer(
        draft: ServerEndpointDraft(name: "Third", host: "192.168.1.79"), mode: .add)
    }
    try await adding.statsGate.waitForEntries(1)
    #expect(windows.switchToServer(id: profile.id))
    await adding.statsGate.releaseAll()
    let added = try await delayedAdd.value.get()
    #expect(windows.savedServers.contains { $0.id == added.state.id })
    #expect(windows.activeServerID == profile.id)
    #expect(store.selectedProfileID() == profile.id)
    #expect(windows.transferScope == .singleServer(profile.id))

    // Reloading credentials must not let an old probe overwrite a later endpoint edit.
    let old = GatedSessionBackend(
      profile: profile, gate: gate, config: try await backend.getSession())
    let reloaded = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in old }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive, usesStubBackendByDefault: true))
    let oldProbe = Task { await reloaded.testServerConnection(id: profile.id) }
    try await old.statsGate.waitForEntries(1)
    reloaded.reloadSavedServer()
    var changed = ServerEndpointDraft(editing: profile, hasStoredPassword: false)
    changed.host = "192.168.1.80"
    let edit = await reloaded.saveServer(
      draft: changed, mode: .edit(existingID: profile.id), expectedProfile: profile,
      verifyConnection: false)
    await old.statsGate.releaseAll()
    await oldProbe.value
    _ = try edit.get()
    #expect(reloaded.serverTestState(for: profile.id) == .idle)
    store.setSelectedProfileID(second.id)

    // An enforcement awaiting its initial read must not write to a removed server.
    let pendingRead = Gate()
    let removed = GatedSessionBackend(
      profile: second, gate: pendingRead, config: try await backend.getSession())
    let combined = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { _ in removed }, localNetworkProber: OfflineProber(),
        resourceChecker: MobileCoreResourceStatus.checkLive,
        proStoreClient: Self.fleetStoreClient(), usesStubBackendByDefault: true))
    await combined.proEntitlement.purchase()
    #expect(combined.switchToCombinedView())
    let enforce = Task { await combined.enforcePTSafeModeNow() }
    try await pendingRead.waitForEntries(1)
    #expect(combined.removeSavedServer(confirmedID: second.id))
    await pendingRead.releaseAll()
    await enforce.value
    let config = try await removed.getSession()
    #expect(config.dhtEnabled)
    #expect(combined.ptSafeAssessment.isUnavailable)
  }

  @Test("Combined safety follows the active daemon and distinguishes same-name servers")
  @MainActor
  func testCombinedActiveSafety() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let a = ServerProfile(name: "NAS", host: "192.168.1.10", port: 9091)
    let b = ServerProfile(name: "NAS", host: "192.168.1.10", port: 9092)
    try store.saveProfiles([a, b])
    store.setSelectedProfileID(a.id)
    let first = StubTorrentBackend(profile: a)
    let second = StubTorrentBackend(profile: b)
    let model = MobileShellModel(
      environment: MobileAppEnvironment(
        store: store, backendFactory: { $0.id == a.id ? first : second },
        resourceChecker: MobileCoreResourceStatus.checkLive,
        proStoreClient: Self.fleetStoreClient(), usesStubBackendByDefault: true))
    await model.proEntitlement.purchase()
    defer { model.fleetCoordinator.deactivate() }
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isVerified)
    #expect(model.switchToCombinedView())
    try await second.setSession(SessionUpdate(dhtEnabled: true))
    await model.fleetCoordinator.refreshAll()
    #expect(model.ptSafeAssessment.isVerified)
    try await first.setSession(SessionUpdate(dhtEnabled: true))
    await model.fleetCoordinator.refreshServer(id: a.id)
    let unsafe = model.fleetCoordinator.unsafeServers
    #expect(unsafe.count == 2)
    #expect(Set(unsafe.map(\.profileName)) == ["NAS"])
    #expect(Set(unsafe.map(\.redactedEndpoint)).count == 2)
    #expect(!model.ptSafeAssessment.isVerified)
    #expect(model.makeCrossProcessServerSummary()?.isPTSafeVerified == false)

    try await first.setSession(SessionUpdate(dhtEnabled: false))
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isVerified)
    // Telemetry-only polls reuse the fleet's older unsafe session.
    let reads = await first.getSessionCallCount
    await model.fleetCoordinator.refreshAll(forceSessionFetch: false)
    #expect(await first.getSessionCallCount == reads)
    #expect(model.ptSafeAssessment.isVerified)
    #expect(model.lastSessionConfig != nil)
    await first.setForcedError(URLError(.notConnectedToInternet))
    await model.fleetCoordinator.refreshServer(id: a.id)
    #expect(!model.ptSafeAssessment.isVerified)
    #expect(model.lastSessionConfig == nil)
  }

  @Test("Editing or removing another server preserves the active inspector and import")
  @MainActor
  func testIndependentServerChanges() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let a = ServerProfile(name: "A", host: "192.168.1.10")
    let b = ServerProfile(
      name: "B", host: "192.168.1.11", username: "user", password: "\u{e9}")
    try store.upsertProfile(a, credentialUpdate: .set)
    try store.upsertProfile(b, credentialUpdate: .set)
    store.setSelectedProfileID(a.id)
    let model = MobileShellModel(
      environment: .stub(store: store), enableAutomaticEntitlementRefresh: false)
    await model.proEntitlement.purchase()
    let pendingA = model.makeImportCoordinator(for: a)
    let pendingB = model.makeImportCoordinator(for: b)
    #expect(pendingA.isDestinationCurrent(a))
    #expect(pendingB.isDestinationCurrent(b))
    var draft = ServerEndpointDraft(editing: b, hasStoredPassword: true)
    draft.credentialMode = .replace
    draft.password = "e\u{301}"
    let edited = try await model.saveServer(
      draft: draft, mode: .edit(existingID: b.id), expectedProfile: b, verifyConnection: false
    ).get().state.profile
    #expect(edited.password.utf8.elementsEqual(draft.password.utf8))
    #expect(!pendingB.isDestinationCurrent(b))
    #expect(pendingA.isDestinationCurrent(a))
    let updatedB = model.makeImportCoordinator(for: edited)
    draft.name = "Renamed"
    _ = try await model.saveServer(
      draft: draft, mode: .edit(existingID: b.id), expectedProfile: edited,
      verifyConnection: false
    ).get()
    #expect(!updatedB.isDestinationCurrent(edited))
    #expect(pendingA.isDestinationCurrent(a))

    await model.transferBrowser.refreshNow(forceFullSync: true)
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    let owner = MobileShellModel.InspectorOwner()
    let id = try #require(StubTorrentBackend.defaultTorrents.first?.id)
    #expect(model.inspectTask(serverID: a.id, torrentID: id, owner: owner))
    #expect(model.ptSafeAssessment.isVerified)
    #expect(model.removeSavedServer(confirmedID: b.id))
    #expect(model.inspectedTask == ScopedTorrentID(serverID: a.id, torrentID: id))
    #expect(model.ptSafeAssessment.isVerified)
    #expect(pendingA.isDestinationCurrent(a))
  }

  @Test("Removing combined servers invalidates safety and restores foreground polling")
  @MainActor
  func testCombinedRemovalResetsActiveServer() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let a = ServerProfile(name: "First", host: "192.168.1.10")
    let b = ServerProfile(name: "Second", host: "192.168.1.11")
    try store.upsertProfile(a, credentialUpdate: .set)
    try store.upsertProfile(b, credentialUpdate: .set)
    store.setSelectedProfileID(a.id)
    let model = MobileShellModel(
      environment: .stub(store: store), enableAutomaticEntitlementRefresh: false)
    await model.proEntitlement.purchase()
    defer { model.handleSceneActivity(.background) }
    #expect(model.switchToCombinedView())
    await model.refreshPTSafeMode(enforceIfPolicyEnabled: false)
    #expect(model.ptSafeAssessment.isVerified)
    #expect(model.removeSavedServer(confirmedID: a.id))
    #expect(model.activeServerID == b.id)
    #expect(model.ptSafeAssessment.isUnavailable)
    #expect(model.lastSessionConfig == nil)
    #expect(model.makeCrossProcessServerSummary()?.isPTSafeVerified == false)

    model.handleSceneActivity(.active)
    #expect(model.removeSavedServer(confirmedID: b.id))
    _ = try await model.saveServer(
      draft: ServerEndpointDraft(name: a.name, host: a.host), mode: .add, verifyConnection: false
    ).get()
    #expect(model.transferBrowser.sceneActivity == .active)
  }

  @Test(
    "TrackerOverrideInputParser supports locale decimals, rejects invalid input, keeps fractions")
  func testTrackerOverrideInputParser() {
    let esLocale = Locale(identifier: "es_ES")
    #expect(TrackerOverrideInputParser.formatHours(1.5, locale: esLocale) == "1,5")
    #expect(
      TrackerOverrideInputParser.formatHours(1.5, locale: Locale(identifier: "en_US")) == "1.5")

    let parsedES = TrackerOverrideInputParser.resolveRule(
      isEnabled: true,
      hoursText: "1,5",
      ratioText: "1,25",
      conditionMode: .both,
      locale: esLocale
    )
    #expect(parsedES.errorMessage == nil)
    #expect(parsedES.rule?.minimumSeedHours == 1.5)
    #expect(parsedES.rule?.targetRatio == 1.25)

    // Changing the display language must not change the regional decimal keyboard.
    L10n.withLanguageMode(.simplifiedChinese) {
      let draft = TrackerOverrideInputParser.resolveRule(
        isEnabled: true,
        hoursText: TrackerOverrideInputParser.formatHours(2.5, locale: esLocale),
        ratioText: TrackerOverrideInputParser.formatRatio(1.5, locale: esLocale),
        conditionMode: .both,
        locale: esLocale
      )
      #expect(draft.rule?.minimumSeedHours == 2.5)
      #expect(draft.rule?.targetRatio == 1.5)
    }

    // Invalid non-empty field must NOT be silently dropped when the other field is valid
    let invalidHours = TrackerOverrideInputParser.resolveRule(
      isEnabled: true,
      hoursText: "abc",
      ratioText: "1.0",
      conditionMode: .either,
      locale: Locale(identifier: "en_US")
    )
    #expect(invalidHours.rule == nil)
    #expect(invalidHours.errorMessage != nil)

    let zeroHours = TrackerOverrideInputParser.resolveRule(
      isEnabled: true,
      hoursText: "0",
      ratioText: "1.0",
      conditionMode: .either,
      locale: Locale(identifier: "en_US")
    )
    #expect(zeroHours.rule == nil)
    #expect(zeroHours.errorMessage != nil)
  }

  @Test("Default stub follows the configured inspector profile")
  @MainActor
  func testDefaultInspectorProfile() async {
    let env = MobileAppEnvironment.stub()
    let profile = ServerProfile(name: "Sample", host: "sample.invalid", engine: .qbittorrent)
    let backend = env.backendFactory(profile)
    #expect(await backend.currentProfile == profile)
    #expect(backend.engineKind == .qbittorrent)
  }

  @Test("MobileShellModel wires RemoteTaskController for inspect, cancel removal, and reset")
  @MainActor
  func testShellModelWiresTaskController() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let profile = ServerProfile(name: "Stub NAS", host: "192.168.1.60", password: "secret")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    let stubBackend = StubTorrentBackend(profile: profile)
    let env = MobileAppEnvironment.stub(
      backend: stubBackend, store: store, localNetworkProber: OfflineProber())
    let model = MobileShellModel(environment: env)
    defer { model.transferBrowser.stopPolling() }

    await model.transferBrowser.refreshNow(forceFullSync: true)
    let firstID = try #require(model.transferBrowser.visibleRows.first?.id)

    let owner = MobileShellModel.InspectorOwner()
    let other = MobileShellModel.InspectorOwner()
    let opened = model.inspectTask(torrentID: firstID, owner: owner)
    #expect(opened)
    let replaced = model.inspectTask(torrentID: firstID, owner: other)
    #expect(!replaced)
    model.dismissInspector(owner: other)
    #expect(model.inspectorOwner === owner)
    await model.taskController.refreshDetail()
    #expect(model.taskController.detail?.id == firstID)

    await model.taskController.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: firstID,
      expectedServerID: profile.id
    )
    #expect(model.taskController.removalConfirmation != nil)
    let errorsURL = try #require(PurePTMobileDeepLink.errorsURL)
    model.handleIncomingURL(errorsURL, navigation: MobileShellNavigationState(), owner: other)
    #expect(model.inspectorOwner === owner)
    #expect(model.taskController.removalConfirmation != nil)
    model.taskController.cancelRemoval()
    #expect(model.taskController.removalConfirmation == nil)
    #expect(!model.shouldCloseAfterRemovalSheet(for: owner, taskID: firstID))

    await model.taskController.prepareRemoval(
      deleteLocalData: false, expectedTorrentID: firstID, expectedServerID: profile.id)
    // Simulate a poll losing the selected transfer while the sheet is still visible.
    model.transferBrowser.selectTorrent(nil)
    #expect(!model.shouldCloseAfterRemovalSheet(for: owner, taskID: firstID))
    model.taskController.cancelRemoval()
    #expect(model.shouldCloseAfterRemovalSheet(for: owner, taskID: firstID))
    #expect(!model.shouldCloseAfterRemovalSheet(for: other, taskID: firstID))
    #expect(model.taskController.dispatchedMutationCount == 0)

    #expect(model.removeSavedServer(confirmedID: profile.id))
    #expect(model.taskController.detail == nil)
  }

  @Test("Changing language refreshes connection guidance and preserves the failed safety check")
  @MainActor
  func testLocalizedConnectionFailure() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let profile = ServerProfile(name: "NAS", host: "192.168.1.25")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    store.setLanguageMode(.english)
    try store.upsertProfile(profile, credentialUpdate: .set)
    let backend = StubTorrentBackend(profile: profile)
    await backend.setForcedError(URLError(.timedOut))
    let model = MobileShellModel(
      environment: .stub(backend: backend, store: store, localNetworkProber: OfflineProber()))
    defer { model.transferBrowser.stopPolling() }

    await L10n.withLanguageMode(.english) {
      await model.testSavedServerConnection()
    }
    guard case .failed(let original) = model.serverTestState else {
      Issue.record("Expected a timeout")
      return
    }
    #expect(original.kind == .timeout)
    model.setLanguageMode(.simplifiedChinese)
    guard case .failed(let localized) = model.serverTestState else {
      Issue.record("Expected the diagnosis to remain available")
      return
    }
    #expect(localized.title == L10n.string("Connection Timed Out", locale: "zh-Hans"))
    #expect(localized.message != original.message)
    #expect(localized.recoverySteps != original.recoverySteps)
    #expect(localized.actions == original.actions)
    #expect(localized.detail == original.detail)
    #expect(model.ptSafeAssessment.state == .unavailable(.disconnected(message: localized.message)))
  }

  @Test("MobileShellLayoutMode adapts between TabView and NavigationSplitView")
  func testLayoutModeResolution() {
    #expect(MobileShellLayoutMode.resolve(isPad: false, horizontalSizeClass: .compact) == .tabs)
    #expect(MobileShellLayoutMode.resolve(isPad: false, horizontalSizeClass: .regular) == .tabs)
    #expect(MobileShellLayoutMode.resolve(isPad: true, horizontalSizeClass: .compact) == .tabs)
    #expect(MobileShellLayoutMode.resolve(isPad: true, horizontalSizeClass: nil) == .tabs)
    #expect(
      MobileShellLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular) == .splitView
    )
  }

  @Test("MobileShellNavigationState preserves section and inspected task across layout transitions")
  @MainActor
  func testNavigationStatePreservation() {
    let nav = MobileShellNavigationState()
    let serverID = UUID()
    let taskID = TorrentID("1111111111111111111111111111111111111111")
    let scoped = ScopedTorrentID(serverID: serverID, torrentID: taskID)

    nav.selectSection(.transfers)
    nav.selectTask(scoped)
    #expect(nav.activeSection == .transfers)
    #expect(nav.inspectedTaskID == taskID)
    #expect(nav.inspectedTask == scoped)

    // Transitioning out of compact tabs into split view must NOT clear the inspected task.
    nav.handleCompactDetailDismiss(in: .splitView)
    #expect(nav.inspectedTaskID == taskID)

    // Switching tabs keeps the task selection intact until explicitly dismissed or cleared.
    nav.selectSection(.safety)
    #expect(nav.activeSection == .safety)
    #expect(nav.inspectedTaskID == taskID)

    // Popping the detail view while genuinely in compact `.tabs` mode clears the selection.
    nav.handleCompactDetailDismiss(in: .tabs)
    #expect(nav.inspectedTaskID == nil)
  }

  @Test("MobileShellModel persists appearance/language and allows same owner to switch tasks")
  @MainActor
  func testAppearanceLanguageAndSameOwnerSwitch() async throws {
    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let profile = ServerProfile(name: "Adaptive NAS", host: "192.168.1.90")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.upsertProfile(profile, credentialUpdate: .set)
    let id1 = TorrentID("1111111111111111111111111111111111111111")
    let id2 = TorrentID("2222222222222222222222222222222222222222")
    let torrents = [
      Torrent(
        id: id1,
        name: "First Release",
        status: .seed,
        percentDone: 1.0,
        totalSize: 1_000_000,
        leftUntilDone: 0,
        rateDownload: 0,
        rateUpload: 100_000,
        uploadRatio: 2.0,
        uploadedEver: 2_000_000,
        downloadedEver: 1_000_000,
        eta: -1,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 1_750_000_000,
        trackerStats: [],
        labels: [],
        isPrivate: true,
        secondsSeeding: 3600
      ),
      Torrent(
        id: id2,
        name: "Second Release",
        status: .download,
        percentDone: 0.5,
        totalSize: 2_000_000,
        leftUntilDone: 1_000_000,
        rateDownload: 200_000,
        rateUpload: 0,
        uploadRatio: 0.0,
        uploadedEver: 0,
        downloadedEver: 1_000_000,
        eta: 5,
        error: 0,
        errorString: "",
        downloadDir: "/downloads",
        addedDate: 1_750_000_100,
        trackerStats: [],
        labels: [],
        isPrivate: true,
        secondsSeeding: 0
      ),
    ]
    let stubBackend = StubTorrentBackend(profile: profile, torrents: torrents)
    let env = MobileAppEnvironment.stub(
      backend: stubBackend, store: store, localNetworkProber: OfflineProber())
    let model = MobileShellModel(environment: env)
    defer { model.transferBrowser.stopPolling() }

    let previousGlobalMode = L10n.languageMode
    model.setAppearanceMode(.dark)
    model.setLanguageMode(.simplifiedChinese)
    #expect(store.loadAppearanceModeRawValue() == "dark")
    #expect(store.loadLanguageMode() == .simplifiedChinese)
    #expect(model.sanitizedDiagnostics.formattedSummary.contains("Dark"))
    #expect(L10n.languageMode == previousGlobalMode)

    let reloaded = MobileShellModel(environment: env)
    defer { reloaded.transferBrowser.stopPolling() }
    #expect(reloaded.appearanceMode == .dark)
    #expect(reloaded.languageMode == .simplifiedChinese)

    await model.transferBrowser.refreshNow(forceFullSync: true)
    let owner = MobileShellModel.InspectorOwner()
    let other = MobileShellModel.InspectorOwner()
    #expect(model.inspectTask(torrentID: id1, owner: owner))
    #expect(model.inspectedTorrentID == id1)
    #expect(model.canInspectTask(for: owner))
    #expect(!model.canInspectTask(for: other))
    #expect(!model.inspectTask(torrentID: id2, owner: other))
    #expect(model.inspectTask(torrentID: id2, owner: owner))
    #expect(model.inspectedTorrentID == id2)

    model.dismissInspector(owner: owner)
    #expect(model.transferBrowser.selectedTorrentID == nil)
    #expect(model.inspectTask(torrentID: id1, owner: other))
    model.reloadSavedServer()
    #expect(model.inspectedTorrentID == nil)
    #expect(model.transferBrowser.selectedTorrentID == nil)
    #expect(model.canInspectTask(for: owner))
  }

  @Test("MobileTheme palette meets WCAG AA contrast across Light and Dark appearances")
  func testMobileThemeContrast() {
    let semanticPairs: [(String, MobileAdaptiveColor, MobileAdaptiveColor)] = [
      ("success", MobileTheme.successForeground, MobileTheme.successSurface),
      ("warning", MobileTheme.warningForeground, MobileTheme.warningSurface),
      ("danger", MobileTheme.dangerForeground, MobileTheme.dangerSurface),
      ("info", MobileTheme.infoForeground, MobileTheme.infoSurface),
      ("activeFilter", MobileTheme.activeFilterForeground, MobileTheme.activeFilterFill),
      ("primaryAction", MobileTheme.primaryActionForeground, MobileTheme.primaryActionFill),
      ("warningAction", MobileTheme.warningActionForeground, MobileTheme.warningActionFill),
    ]

    for (name, fg, bg) in semanticPairs {
      let lightRatio = fg.light.contrastRatio(with: bg.light)
      let darkRatio = fg.dark.contrastRatio(with: bg.dark)
      #expect(lightRatio >= 4.5, "Light \(name) contrast \(lightRatio) < 4.5")
      #expect(darkRatio >= 4.5, "Dark \(name) contrast \(darkRatio) < 4.5")
    }

    for (name, fg) in [
      ("success", MobileTheme.successForeground),
      ("warning", MobileTheme.warningForeground),
      ("danger", MobileTheme.dangerForeground),
      ("info", MobileTheme.infoForeground),
    ] {
      let lightBaseRatio = fg.light.contrastRatio(with: MobileTheme.lightBaseSurface)
      let darkBaseRatio = fg.dark.contrastRatio(with: MobileTheme.darkBaseSurface)
      #expect(lightBaseRatio >= 4.5, "Light base \(name) contrast \(lightBaseRatio) < 4.5")
      #expect(darkBaseRatio >= 4.5, "Dark base \(name) contrast \(darkBaseRatio) < 4.5")
    }
  }

  @Test("Mobile shell sections, appearance subtitles, and safety warnings localize cleanly")
  func testMobileNavigationAndSafetyLocalization() {
    L10n.withLanguageMode(.simplifiedChinese) {
      #expect(MobileShellSection.transfers.title == "传输")
      #expect(MobileShellSection.safety.title == "安全")
      #expect(MobileShellSection.server.title == "服务器")
      #expect(MobileShellSection.settings.title == "设置")
      #expect(MobileAppearanceMode.system.label == "跟随系统")
      #expect(MobileAppearanceMode.light.label == "浅色")
      #expect(MobileAppearanceMode.dark.label == "深色")
      #expect(!mobileLanguageSubtitle(for: .system).contains("macOS"))
      #expect(L10n.string("Deletion Blocked") == "删除已阻止")
      #expect(L10n.string("Safety Warning") == "安全警告")
      #expect(L10n.string("Remove Task & Delete Remote Data") != "Remove Task & Delete Remote Data")
    }

    L10n.withLanguageMode(.english) {
      #expect(MobileShellSection.settings.title == "Settings")
      #expect(!mobileLanguageSubtitle(for: .system).contains("macOS"))
    }
  }

  @Test("MobileShellModel handles Pro multi-server switching, colliding IDs, and revocation")
  @MainActor
  func testMultiServerSwitchingCollidingIDsAndRevocation() async throws {
    actor TrackingBackend: TorrentBackend {
      nonisolated let engineKind: EngineKind
      private(set) var currentProfile: ServerProfile
      private(set) var currentProfileEpoch: UInt64 = 1
      private(set) var sessionSyncState = BackendSessionSyncState(
        sessionID: "tracking-session",
        rotationCount: 0
      )
      private var torrents: [Torrent]
      private(set) var pausedCalls: [[TorrentID]] = []
      private(set) var removedCalls: [([TorrentID], Bool)] = []

      init(profile: ServerProfile, torrents: [Torrent]) {
        self.engineKind = profile.engine
        self.currentProfile = profile
        self.torrents = torrents
      }

      func syncProfile(_ profile: ServerProfile) {
        currentProfile = profile
      }

      func updateProfile(_ newProfile: ServerProfile) {
        currentProfile = newProfile
        currentProfileEpoch &+= 1
      }

      func clearSession() {
        sessionSyncState = BackendSessionSyncState(sessionID: nil, rotationCount: 0)
      }

      func getSession() async throws -> SessionConfig {
        try await getSession(timeout: 10)
      }

      func getSession(timeout: TimeInterval) async throws -> SessionConfig {
        SessionConfig(
          version: "4.0.6",
          rpcVersion: 17,
          downloadDir: "/downloads",
          dhtEnabled: false,
          pexEnabled: false,
          lpdEnabled: false
        )
      }

      func setSession(_ updates: SessionUpdate) async throws {}
      func enforcePTSafeMode() async throws {}

      func getSessionStats() async throws -> SessionStats {
        try await getSessionStats(timeout: 10)
      }

      func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
        SessionStats(
          activeTorrentCount: torrents.count,
          downloadSpeed: torrents.reduce(0) { $0 + $1.rateDownload },
          pausedTorrentCount: 0,
          torrentCount: torrents.count,
          uploadSpeed: torrents.reduce(0) { $0 + $1.rateUpload }
        )
      }

      func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
        torrents.map(FleetTorrentSummary.init(torrent:))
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
        TorrentDeltaResponse(
          torrents: torrents,
          removedIDs: [],
          sessionStats: try await getSessionStats()
        )
      }

      func getTorrentDelta(
        target: TorrentQueryTarget,
        includeFiles: Bool,
        includeFileStats: Bool?,
        includePeers: Bool,
        includePieces: Bool
      ) async throws -> TorrentDeltaResponse {
        try await getRecentlyActiveTorrents()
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
        AddTorrentResult(
          id: TorrentID("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
          transmissionID: 1,
          name: "added.iso",
          hashString: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          isDuplicate: false
        )
      }

      func addTorrent(
        filenameOrMagnet: String,
        downloadDir: String?,
        paused: Bool,
        labels: [String],
        canSubmit: TorrentAddCheck?
      ) async throws -> AddTorrentResult {
        try await addTorrent(
          metainfoBase64: "",
          downloadDir: downloadDir,
          paused: paused,
          labels: labels,
          filesUnwanted: [],
          canSubmit: canSubmit
        )
      }

      func startTorrents(ids: [TorrentID]?) async throws {}

      func stopTorrents(ids: [TorrentID]?) async throws {
        pausedCalls.append(ids ?? [])
      }

      func verifyTorrents(ids: [TorrentID]) async throws {}
      func reannounceTorrents(ids: [TorrentID]) async throws {}

      func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
        removedCalls.append((ids, deleteLocalData))
      }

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

    final class BackendBox: @unchecked Sendable {
      let hostA: String
      let backendA: TrackingBackend
      let backendB: TrackingBackend

      init(hostA: String, backendA: TrackingBackend, backendB: TrackingBackend) {
        self.hostA = hostA
        self.backendA = backendA
        self.backendB = backendB
      }

      func backend(for profile: ServerProfile) -> TrackingBackend {
        profile.host == hostA ? backendA : backendB
      }
    }

    let defaults = try #require(MobileTestDefaults(suiteName: nil))
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)

    let sharedID = TorrentID("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    let profileA = ServerProfile(
      id: UUID(),
      name: "Alpha NAS",
      host: "192.168.1.50",
      engine: .transmission
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Beta qBit",
      host: "192.168.1.60",
      port: 8080,
      rpcPath: "/api/v2",
      engine: .qbittorrent
    )
    let torrentA = Torrent(
      id: sharedID,
      name: "Alpha Release",
      status: .download,
      percentDone: 0.5,
      totalSize: 1_000_000,
      leftUntilDone: 500_000,
      rateDownload: 1024,
      rateUpload: 0,
      uploadRatio: 0.5,
      uploadedEver: 500_000,
      downloadedEver: 500_000,
      eta: 500,
      error: 0,
      errorString: "",
      downloadDir: "/alpha",
      addedDate: 1_735_000_000,
      isPrivate: true
    )
    let torrentB = Torrent(
      id: sharedID,
      name: "Beta Release",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 2048,
      uploadRatio: 2.0,
      uploadedEver: 4_000_000,
      downloadedEver: 2_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/beta",
      addedDate: 1_735_000_100,
      isPrivate: true
    )

    let box = BackendBox(
      hostA: profileA.host,
      backendA: TrackingBackend(profile: profileA, torrents: [torrentA]),
      backendB: TrackingBackend(profile: profileB, torrents: [torrentB])
    )
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { profile in
        box.backend(for: profile)
      },
      resourceChecker: MobileCoreResourceStatus.checkLive,
      proStoreClient: Self.fleetStoreClient(),
      usesStubBackendByDefault: true
    )
    let model = MobileShellModel(environment: env)
    let owner = MobileShellModel.InspectorOwner()

    // Save first server on Free.
    _ = try await model.saveServer(
      draft: ServerEndpointDraft(name: profileA.name, host: profileA.host, password: "pw-a"),
      mode: .add,
      verifyConnection: false
    ).get()
    let savedA = try #require(model.savedServer?.profile)
    await box.backendA.syncProfile(savedA)

    // Free blocks a second server and combined view.
    let secondBlocked = await model.saveServer(
      draft: ServerEndpointDraft(name: profileB.name, host: profileB.host, password: "pw-b"),
      mode: .add,
      verifyConnection: false
    )
    guard case .failure(.proRequired) = secondBlocked else {
      Issue.record("Expected .proRequired on Free tier")
      return
    }
    #expect(!model.switchToCombinedView())

    // Upgrade to Pro, add second server, and activate combined view.
    await model.proEntitlement.purchase()
    let savedB = try await model.saveServer(
      draft: ServerEndpointDraft(
        name: profileB.name,
        engine: .qbittorrent,
        host: profileB.host,
        portText: "8080",
        basePath: "/api/v2",
        password: "pw-b"
      ),
      mode: .add,
      verifyConnection: false
    ).get().state.profile
    await box.backendB.syncProfile(savedB)

    #expect(model.savedServers.count == 2)
    // A late selection from A must not open A's controls with B's cached transfer.
    await model.transferBrowser.refreshNow(forceFullSync: true)
    #expect(model.activeServerID == savedB.id)
    #expect(model.transferBrowser.torrent(for: sharedID)?.name == "Beta Release")
    #expect(!model.inspectTask(serverID: savedA.id, torrentID: sharedID, owner: owner))
    #expect(model.inspectedTask == nil)

    #expect(model.switchToCombinedView())
    #expect(model.isCombinedViewActive)

    await model.fleetCoordinator.refreshAll(forceSessionFetch: true)
    #expect(model.fleetCoordinator.visibleRows.count == 2)

    // Inspecting colliding ID on Server A binds strictly to Server A and routes RPCs only there.
    #expect(model.inspectTask(serverID: savedA.id, torrentID: sharedID, owner: owner))
    await model.taskController.refreshDetail()
    #expect(model.inspectedTask == ScopedTorrentID(serverID: savedA.id, torrentID: sharedID))
    #expect(model.taskController.detail?.serverID == savedA.id)
    #expect(model.taskController.detail?.engine == .transmission)

    await model.taskController.pause(expectedTorrentID: sharedID, expectedServerID: savedA.id)
    #expect(await box.backendA.pausedCalls == [[sharedID]])
    #expect(await box.backendB.pausedCalls.isEmpty)

    await model.taskController.prepareRemoval(
      deleteLocalData: false,
      expectedTorrentID: sharedID,
      expectedServerID: savedA.id
    )
    await model.taskController.confirmRemoval()
    #expect(await box.backendA.removedCalls.count == 1)
    #expect(await box.backendB.removedCalls.isEmpty)

    let pendingImport = model.makeImportCoordinator(for: savedA)
    #expect(pendingImport.isDestinationCurrent(savedA))

    // Revoke Pro: profiles and credentials stay retained, combined view exits to single server.
    await model.proEntitlement.refreshEntitlements()
    #expect(model.purchaseState == .revokedPro)
    #expect(model.needsFreeServerSelection)
    #expect(!model.isCombinedViewActive)
    #expect(model.savedServers.count == 2)
    #expect(credentials.snapshot() == [savedA.id: "pw-a", savedB.id: "pw-b"])

    #expect(!pendingImport.isDestinationCurrent(savedA))
    let freeImport = model.makeImportCoordinator(for: savedB)
    #expect(freeImport.isDestinationCurrent(savedB))

    // User can choose either retained server as the active Free server.
    #expect(model.switchToServer(id: savedA.id))
    #expect(model.activeServerID == savedA.id)
    #expect(!model.switchToServer(id: savedB.id))
    #expect(!model.switchToCombinedView())
    #expect(!model.inspectTask(serverID: savedB.id, torrentID: sharedID, owner: owner))
    #expect(!freeImport.isDestinationCurrent(savedB))
    #expect(model.makeImportCoordinator(for: savedA).isDestinationCurrent(savedA))

    // Restore Pro: both profiles and combined view return with no reconfiguration.
    await model.proEntitlement.restorePurchases()
    #expect(model.proEntitlement.feedback == .restored)
    #expect(model.switchToCombinedView())
    #expect(model.isCombinedViewActive)
    #expect(model.savedServers.count == 2)

    // Editing the inspected server while in combined view must close the stale inspector.
    await model.fleetCoordinator.refreshAll(forceSessionFetch: true)
    #expect(model.inspectTask(serverID: savedB.id, torrentID: sharedID, owner: owner))
    #expect(model.inspectedTask == ScopedTorrentID(serverID: savedB.id, torrentID: sharedID))
    var editB = ServerEndpointDraft(editing: savedB, hasStoredPassword: true)
    editB.name = "Beta qBit Renamed"
    _ = try await model.saveServer(
      draft: editB,
      mode: .edit(existingID: savedB.id),
      expectedProfile: savedB,
      verifyConnection: false
    ).get()
    #expect(model.inspectedTask == nil)
    #expect(model.fleetCoordinator.selectedScopedID == nil)

    // A concurrent save can reload the whole list while a removal sheet owns the inspector.
    #expect(model.inspectTask(serverID: savedA.id, torrentID: sharedID, owner: owner))
    await model.taskController.refreshDetail()
    await model.taskController.prepareRemoval(
      deleteLocalData: false, expectedTorrentID: sharedID, expectedServerID: savedA.id)
    #expect(model.taskController.removalConfirmation != nil)
    var moved = savedA
    moved.host = "192.168.1.88"
    try store.upsertProfile(moved, credentialUpdate: .keep)
    model.reloadSavedServer()
    #expect(model.inspectedTask == nil)
    #expect(model.taskController.removalConfirmation == nil)
    await model.taskController.confirmRemoval()
    #expect(await box.backendA.removedCalls.count == 1)
    #expect(await box.backendB.removedCalls.isEmpty)
  }
}
