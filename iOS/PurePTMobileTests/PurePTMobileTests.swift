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
}
