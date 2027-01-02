import Foundation
import PurePTCore
import PurePTFoundationModels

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
  let transportFactory: @Sendable (ServerProfile) -> any RPCTransport
  let localNetworkProber: any LocalNetworkPermissionProbing
  let resourceChecker: @Sendable () -> MobileCoreResourceStatus
  let proStoreClient: any MobileProStoreClient
  let sharedEntitlementMirror: MobileProEntitlementMirror
  let sharedExtensionStateMirror: MobileShareExtensionSharedStateMirror
  let externalAIConfigStore: AskPurePTExternalProviderConfigStore
  let externalAICredentialStore: AskPurePTExternalProviderCredentialStore
  let externalAIHTTPTransport: any AskPurePTExternalHTTPTransport
  let usesStubBackendByDefault: Bool
  let syncGlobalLanguageMode: Bool

  init(
    store: PurePTStore,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    transportFactory: @escaping @Sendable (ServerProfile) -> any RPCTransport =
      SingleServerProfileController.defaultTransport(for:),
    localNetworkProber: any LocalNetworkPermissionProbing = SystemLocalNetworkPermissionProber(),
    resourceChecker: @escaping @Sendable () -> MobileCoreResourceStatus,
    proStoreClient: any MobileProStoreClient = StoreKitMobileProClient(),
    sharedEntitlementMirror: MobileProEntitlementMirror = .disabled,
    sharedExtensionStateMirror: MobileShareExtensionSharedStateMirror = .disabled,
    externalAIConfigStore: AskPurePTExternalProviderConfigStore =
      AskPurePTExternalProviderConfigStore(),
    externalAICredentialStore: AskPurePTExternalProviderCredentialStore =
      AskPurePTExternalProviderCredentialStore(),
    externalAIHTTPTransport: any AskPurePTExternalHTTPTransport = URLSessionExternalHTTPTransport(),
    usesStubBackendByDefault: Bool,
    syncGlobalLanguageMode: Bool = false
  ) {
    self.store = store
    self.backendFactory = backendFactory
    self.transportFactory = transportFactory
    self.localNetworkProber = localNetworkProber
    self.resourceChecker = resourceChecker
    self.proStoreClient = proStoreClient
    self.sharedEntitlementMirror = sharedEntitlementMirror
    self.sharedExtensionStateMirror = sharedExtensionStateMirror
    self.externalAIConfigStore = externalAIConfigStore
    self.externalAICredentialStore = externalAICredentialStore
    self.externalAIHTTPTransport = externalAIHTTPTransport
    self.usesStubBackendByDefault = usesStubBackendByDefault
    self.syncGlobalLanguageMode = syncGlobalLanguageMode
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
    environment: [String: String] = ProcessInfo.processInfo.environment,
    groupContainer: (String) -> URL? = {
      FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
    },
    makeMirror: (String) -> MobileProEntitlementMirror = MobileProEntitlementMirror.suite,
    makeShareStateMirror: (String) -> MobileShareExtensionSharedStateMirror =
      MobileShareExtensionSharedStateMirror.suite
  ) -> MobileAppEnvironment {
    if processArguments.contains(stubBackendLaunchArgument)
      || environment[stubBackendEnvKey] == "1"
    {
      return .stub()
    }
    // iOS cannot enumerate signing entitlements. Only use a suite the host can access.
    let group = PurePTStore.resolveAppGroupIdentifier(environment: environment)
    let hasGroupContainer = groupContainer(group) != nil
    let mirror: MobileProEntitlementMirror = hasGroupContainer ? makeMirror(group) : .disabled
    let shareStateMirror: MobileShareExtensionSharedStateMirror =
      hasGroupContainer ? makeShareStateMirror(group) : .disabled
    return MobileAppEnvironment(
      store: PurePTStore(userDefaults: .standard, credentialStore: KeychainCredentialStore()),
      backendFactory: { profile in TorrentBackendFactory.makeBackend(profile: profile) },
      transportFactory: SingleServerProfileController.defaultTransport(for:),
      localNetworkProber: SystemLocalNetworkPermissionProber(),
      resourceChecker: MobileCoreResourceStatus.checkLive,
      proStoreClient: StoreKitMobileProClient(),
      sharedEntitlementMirror: mirror,
      sharedExtensionStateMirror: shareStateMirror,
      usesStubBackendByDefault: false,
      syncGlobalLanguageMode: true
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
    proStoreClient: any MobileProStoreClient = StubMobileProStoreClient(),
    sharedEntitlementMirror: MobileProEntitlementMirror = .disabled,
    sharedExtensionStateMirror: MobileShareExtensionSharedStateMirror = .disabled,
    externalAIConfigStore: AskPurePTExternalProviderConfigStore? = nil,
    externalAICredentialStore: AskPurePTExternalProviderCredentialStore? = nil,
    externalAIHTTPTransport: any AskPurePTExternalHTTPTransport =
      OfflineStubExternalHTTPTransport()
  ) -> MobileAppEnvironment {
    let resolvedConfigStore =
      externalAIConfigStore
      ?? AskPurePTExternalProviderConfigStore(
        userDefaults: UserDefaults(suiteName: "com.purept.ios.stub.\(UUID().uuidString)")
          ?? .standard
      )
    let resolvedCredentialStore =
      externalAICredentialStore
      ?? AskPurePTExternalProviderCredentialStore(secretStore: InMemoryCredentialStore())
    return MobileAppEnvironment(
      store: store,
      backendFactory: { profile in backend ?? StubTorrentBackend(profile: profile) },
      transportFactory: SingleServerProfileController.defaultTransport(for:),
      localNetworkProber: localNetworkProber,
      resourceChecker: resourceChecker,
      proStoreClient: proStoreClient,
      sharedEntitlementMirror: sharedEntitlementMirror,
      sharedExtensionStateMirror: sharedExtensionStateMirror,
      externalAIConfigStore: resolvedConfigStore,
      externalAICredentialStore: resolvedCredentialStore,
      externalAIHTTPTransport: externalAIHTTPTransport,
      usesStubBackendByDefault: true,
      syncGlobalLanguageMode: false
    )
  }
}
