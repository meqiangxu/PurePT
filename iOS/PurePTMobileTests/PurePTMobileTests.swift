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

  @Test("MobileShellModel adds, persists, preserves on failed edit, replaces, and removes server")
  @MainActor
  func testSingleServerLifecycleOnMobileShellModel() async {
    let suiteName = "com.purept.ios.server-tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let unrelatedID = UUID()
    let credentials = InMemoryCredentialStore(initialPasswords: [unrelatedID: "unrelated-secret"])
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let stubBackend = StubTorrentBackend()
    let env = MobileAppEnvironment.stub(backend: stubBackend, store: store)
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
    #expect(relaunched.removeSavedServer())
    #expect(relaunched.savedServer == nil)
    #expect(credentials.snapshot()[originalID] == nil)
    #expect(credentials.snapshot()[unrelatedID] == "unrelated-secret")
  }

  @Test("Stale testSavedServerConnection completion does not overwrite state after removal")
  @MainActor
  func testStaleServerTestIgnoredAfterRemoval() async {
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

    let suiteName = "com.purept.ios.stale-test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defer { defaults.removePersistentDomain(forName: suiteName) }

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
      resourceChecker: MobileCoreResourceStatus.checkLive,
      usesStubBackendByDefault: false
    )
    let model = MobileShellModel(environment: env)
    #expect(model.savedServer?.profile.id == profile.id)

    let entryTask = Task { await transport.waitForRequestEntry() }
    let testTask = Task { await model.testSavedServerConnection() }
    await entryTask.value

    #expect(model.removeSavedServer())
    #expect(model.serverTestState == .idle)

    transport.resumeWithTimeout()
    await testTask.value

    #expect(model.savedServer == nil)
    #expect(model.serverTestState == .idle)
  }
}
