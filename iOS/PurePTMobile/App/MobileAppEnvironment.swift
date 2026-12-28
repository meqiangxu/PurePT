import Foundation
import PurePTCore

/// Snapshot of `PurePTCore` bundled resources resolved inside the mobile app bundle.
struct MobileCoreResourceStatus: Equatable, Sendable {
  let catalogFound: Bool
  let trackerDictionaryFound: Bool
  let trackerErrorEntryCount: Int
  let localizedPTSafeLabel: String

  /// True when both the localization catalog and tracker error dictionary resolve cleanly.
  var allResourcesAvailable: Bool {
    catalogFound && trackerDictionaryFound && trackerErrorEntryCount > 0
  }

  /// Resolves resource status directly from `PurePTCore`.
  static func checkLive() -> MobileCoreResourceStatus {
    MobileCoreResourceStatus(
      catalogFound: L10n.cachedCatalog() != nil,
      trackerDictionaryFound: TrackerErrorDictionary.dictionaryURL() != nil,
      trackerErrorEntryCount: TrackerErrorDictionary.shared.entries.count,
      localizedPTSafeLabel: L10n.string("PT Safe")
    )
  }
}

/// Dependency container supporting live Keychain/RPC wiring and credential-free stub injection.
struct MobileAppEnvironment: Sendable {
  static let stubBackendLaunchArgument = "--use-stub-backend"
  static let stubBackendEnvKey = "PUREPT_MOBILE_STUB_BACKEND"

  let store: PurePTStore
  let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  let resourceChecker: @Sendable () -> MobileCoreResourceStatus
  let usesStubBackendByDefault: Bool

  /// Builds the live environment, or switches to stub mode when launch flags request it.
  static func live(
    processArguments: [String] = ProcessInfo.processInfo.arguments,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> MobileAppEnvironment {
    if processArguments.contains(stubBackendLaunchArgument)
      || environment[stubBackendEnvKey] == "1"
    {
      return .stub()
    }
    return MobileAppEnvironment(
      store: PurePTStore(userDefaults: .standard, credentialStore: KeychainCredentialStore()),
      backendFactory: { profile in TorrentBackendFactory.makeBackend(profile: profile) },
      resourceChecker: MobileCoreResourceStatus.checkLive,
      usesStubBackendByDefault: false
    )
  }

  /// Builds an isolated environment backed by `StubTorrentBackend` with zero real credentials.
  static func stub(
    backend: StubTorrentBackend = StubTorrentBackend(),
    store: PurePTStore = PurePTStore(
      userDefaults: UserDefaults(suiteName: "com.purept.ios.stub") ?? .standard,
      credentialStore: InMemoryCredentialStore()
    ),
    resourceChecker: @escaping @Sendable () -> MobileCoreResourceStatus =
      MobileCoreResourceStatus.checkLive
  ) -> MobileAppEnvironment {
    MobileAppEnvironment(
      store: store,
      backendFactory: { _ in backend },
      resourceChecker: resourceChecker,
      usesStubBackendByDefault: true
    )
  }
}
