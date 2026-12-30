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
  static let proEntitlementLaunchArgument = "--mobile-pro"
  static let proEntitlementEnvKey = "PUREPT_MOBILE_PRO"

  let store: PurePTStore
  let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  let transportFactory: @Sendable (ServerProfile) -> any RPCTransport
  let localNetworkProber: any LocalNetworkPermissionProbing
  let resourceChecker: @Sendable () -> MobileCoreResourceStatus
  let usesStubBackendByDefault: Bool
  let syncGlobalLanguageMode: Bool
  let initialPurchaseState: MobilePurchaseState?

  init(
    store: PurePTStore,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    transportFactory: @escaping @Sendable (ServerProfile) -> any RPCTransport =
      SingleServerProfileController.defaultTransport(for:),
    localNetworkProber: any LocalNetworkPermissionProbing = SystemLocalNetworkPermissionProber(),
    resourceChecker: @escaping @Sendable () -> MobileCoreResourceStatus,
    usesStubBackendByDefault: Bool,
    syncGlobalLanguageMode: Bool = false,
    initialPurchaseState: MobilePurchaseState? = nil
  ) {
    self.store = store
    self.backendFactory = backendFactory
    self.transportFactory = transportFactory
    self.localNetworkProber = localNetworkProber
    self.resourceChecker = resourceChecker
    self.usesStubBackendByDefault = usesStubBackendByDefault
    self.syncGlobalLanguageMode = syncGlobalLanguageMode
    self.initialPurchaseState = initialPurchaseState
  }

  /// Builds a `SingleServerProfileController` wired to this environment's store and transports.
  func makeServerController(requestTimeout: TimeInterval = 10) -> SingleServerProfileController {
    let stubMode = usesStubBackendByDefault
    let customBackendFactory = backendFactory
    return SingleServerProfileController(
      store: store,
      transportFactory: transportFactory,
      backendFactory: { profile, transport in
        if stubMode {
          return customBackendFactory(profile)
        }
        return TorrentBackendFactory.makeBackend(profile: profile, transport: transport)
      },
      localNetworkProber: localNetworkProber,
      requestTimeout: requestTimeout
    )
  }

  /// Builds a `FleetMonitor` wired to this environment's backend factory or live transport.
  func makeFleetMonitor(
    requestTimeout: TimeInterval = FleetMonitor.defaultRequestTimeout
  ) -> FleetMonitor {
    if usesStubBackendByDefault {
      let customBackendFactory = backendFactory
      return FleetMonitor(
        requestTimeout: requestTimeout,
        backendFactory: { profile, _ in customBackendFactory(profile) }
      )
    }
    return FleetMonitor(
      transport: FleetMonitor.defaultSession,
      requestTimeout: requestTimeout
    )
  }

  /// Builds the live environment, or switches to stub mode when launch flags request it.
  static func live(
    processArguments: [String] = ProcessInfo.processInfo.arguments,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> MobileAppEnvironment {
    let proOverride: MobilePurchaseState? =
      (processArguments.contains(proEntitlementLaunchArgument)
        || environment[proEntitlementEnvKey] == "1") ? .pro : nil
    if processArguments.contains(stubBackendLaunchArgument)
      || environment[stubBackendEnvKey] == "1"
    {
      return .stub(initialPurchaseState: proOverride)
    }
    return MobileAppEnvironment(
      store: PurePTStore(userDefaults: .standard, credentialStore: KeychainCredentialStore()),
      backendFactory: { profile in TorrentBackendFactory.makeBackend(profile: profile) },
      transportFactory: SingleServerProfileController.defaultTransport(for:),
      localNetworkProber: SystemLocalNetworkPermissionProber(),
      resourceChecker: MobileCoreResourceStatus.checkLive,
      usesStubBackendByDefault: false,
      syncGlobalLanguageMode: true,
      initialPurchaseState: proOverride
    )
  }

  /// Builds an isolated environment backed by `StubTorrentBackend` with zero real credentials.
  static func stub(
    backend: StubTorrentBackend? = nil,
    store: PurePTStore = PurePTStore(
      userDefaults: UserDefaults(suiteName: "com.purept.ios.stub") ?? .standard,
      credentialStore: InMemoryCredentialStore()
    ),
    localNetworkProber: any LocalNetworkPermissionProbing = SystemLocalNetworkPermissionProber(),
    resourceChecker: @escaping @Sendable () -> MobileCoreResourceStatus =
      MobileCoreResourceStatus.checkLive,
    initialPurchaseState: MobilePurchaseState? = nil
  ) -> MobileAppEnvironment {
    MobileAppEnvironment(
      store: store,
      backendFactory: { profile in backend ?? StubTorrentBackend(profile: profile) },
      transportFactory: SingleServerProfileController.defaultTransport(for:),
      localNetworkProber: localNetworkProber,
      resourceChecker: resourceChecker,
      usesStubBackendByDefault: true,
      syncGlobalLanguageMode: false,
      initialPurchaseState: initialPurchaseState
    )
  }
}
