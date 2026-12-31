import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #350 Share Extension Host Integration")
struct Issue350ShareExtensionHostTests {
  private final class IsolatedDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
      lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
      lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
      lock.withLock { values.removeValue(forKey: key) }
    }
  }

  private static func makeIsolatedEnv(
    proClient: any MobileProStoreClient = StubMobileProStoreClient()
  ) throws -> (
    MobileAppEnvironment,
    PurePTStore,
    MobileShareExtensionSharedStateMirror,
    MobileProEntitlementMirror,
    IsolatedDefaults
  ) {
    let hostDefaults = try #require(IsolatedDefaults(suiteName: nil))
    let sharedDefaults = try #require(IsolatedDefaults(suiteName: nil))
    let store = PurePTStore(userDefaults: hostDefaults, credentialStore: InMemoryCredentialStore())
    let sharedBox = UserDefaultsBox(sharedDefaults)
    let stateMirror = MobileShareExtensionSharedStateMirror(defaultsBox: sharedBox)
    let entMirror = MobileProEntitlementMirror(defaultsBox: sharedBox)
    let env = MobileAppEnvironment.stub(
      store: store,
      proStoreClient: proClient,
      sharedEntitlementMirror: entMirror,
      sharedExtensionStateMirror: stateMirror
    )
    return (env, store, stateMirror, entMirror, sharedDefaults)
  }

  @Test("Host mirrors credential-free shared state on mutations and marks corrupt stores")
  @MainActor
  func testHostMirrorsSharedStateWithoutSecrets() async throws {
    let tx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 7,
      originalTransactionID: 7,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
    )
    let proClient = StubMobileProStoreClient(entitlementResult: .entitled(tx))
    let (env, store, stateMirror, _, sharedDefaults) = try Self.makeIsolatedEnv(
      proClient: proClient
    )
    let model = MobileShellModel(environment: env, enableAutomaticEntitlementRefresh: false)
    await model.proEntitlement.refreshEntitlements()

    var draft = ServerEndpointDraft(engine: .transmission)
    draft.name = "Home NAS"
    draft.host = "nas.example.com"
    draft.portText = "9091"
    draft.username = "alice"
    draft.password = "NEVER_MIRROR_THIS_PASSWORD_999"

    let saveResult = await model.saveServer(
      draft: draft,
      mode: .add,
      verifyConnection: false
    )
    guard case .success(let saved) = saveResult else {
      Issue.record("Expected server save success")
      return
    }

    try model.addDirectoryPreset("/volume1/media", to: saved.state.id)
    let rule = MobileAutoCategoryRule(
      name: "Linux ISOs",
      priority: 10,
      trackerHost: "ubuntu.com",
      directoryPreset: "/volume1/media"
    )
    try model.upsertAutoCategoryRule(rule)
    model.setPTSafeModeEnabled(false)
    model.setLanguageMode(.simplifiedChinese)
    model.setAppearanceMode(.dark)

    let mirrored = try #require(stateMirror.loadState())
    #expect(mirrored.servers.count == 1)
    #expect(mirrored.servers[0].hasStoredPassword == true)
    #expect(mirrored.selectedServerID == saved.state.id)
    #expect(mirrored.servers[0].downloadDirPresets == ["/volume1/media"])
    #expect(mirrored.autoCategoryRules.count == 1)
    #expect(mirrored.ptSafeModeEnabled == false)
    #expect(mirrored.languageMode == .simplifiedChinese)
    #expect(mirrored.appearanceModeRawValue == "dark")
    #expect(mirrored.isHostStoreUnavailable == false)

    let rawData = try #require(
      sharedDefaults.object(forKey: AppPersistenceKeys.mobileShareExtensionState) as? Data
    )
    let rawJSON = String(decoding: rawData, as: UTF8.self)
    #expect(!rawJSON.contains("NEVER_MIRROR_THIS_PASSWORD_999"))
    #expect(!rawJSON.contains("\"password\""))

    // Corrupt store sets isHostStoreUnavailable = true.
    store.userDefaultsBox.defaults.set(Data("{bad-json".utf8), forKey: AppPersistenceKeys.profiles)
    model.reloadSavedServer()
    let corruptMirror = try #require(stateMirror.loadState())
    #expect(corruptMirror.isHostStoreUnavailable == true)
    #expect(corruptMirror.servers.isEmpty)
  }

  @Test("Host and Share Extension bundle metadata and activation rules stay aligned")
  func testBundleMetadataAndEntitlementParity() throws {
    let appBundle = Bundle.main
    let pluginsURL = try #require(appBundle.builtInPlugInsURL)
    let appexURL = pluginsURL.appendingPathComponent("PurePTShareExtension.appex")
    let appexBundle = try #require(Bundle(url: appexURL))

    #expect(
      appexBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        == appBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    )
    #expect(
      appexBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        == appBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    )
    #expect(
      appexBundle.object(forInfoDictionaryKey: "PurePTAppGroupIdentifier") as? String
        == appBundle.object(forInfoDictionaryKey: "PurePTAppGroupIdentifier") as? String
    )
    #expect(
      appexBundle.object(forInfoDictionaryKey: "PurePTKeychainAccessGroupSuffix") as? String
        == appBundle.object(forInfoDictionaryKey: "PurePTKeychainAccessGroupSuffix") as? String
    )

    let nsExtension = try #require(
      appexBundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any]
    )
    let attributes = try #require(nsExtension["NSExtensionAttributes"] as? [String: Any])
    let rule = try #require(attributes["NSExtensionActivationRule"] as? String)
    #expect(!rule.contains("TRUEPREDICATE"))
    #expect(rule.contains("SUBQUERY"))
    #expect(rule.contains("org.bittorrent.torrent"))
    #expect(rule.contains("public.url"))
    #expect(rule.contains("public.plain-text"))
  }
}
