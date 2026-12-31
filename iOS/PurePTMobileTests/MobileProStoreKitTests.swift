import Foundation
import PurePTCore
import StoreKit
import StoreKitTest
import Testing

@testable import PurePTMobile

@Suite("PurePTMobile StoreKit 2", .serialized)
struct MobileProStoreKitTests {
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
      lock.withLock { values[key] = nil }
    }
  }

  private static func configURL(named name: String) throws -> URL {
    let bundle = Bundle(for: BundleToken.self)
    if let direct = bundle.url(forResource: name, withExtension: "storekit") {
      return direct
    }
    throw CocoaError(.fileNoSuchFile)
  }

  private final class BundleToken {}

  private static func makeSession(configName: String = "PurePTMobile") throws -> SKTestSession {
    let url = try configURL(named: configName)
    let session = try SKTestSession(contentsOf: url)
    session.resetToDefaultState()
    session.clearTransactions()
    session.disableDialogs = true
    return session
  }

  // The simulator delivers StoreKit events on its own schedule. Keep observation
  // live and wait for the expected state, without synthesizing a refresh on timeout.
  @MainActor
  private static func waitForStoreKit(
    _ message: Comment, until ready: @MainActor () async throws -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while try await !ready() {
      try #require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  // StoreKitTest can replay a prior purchase after the first empty read.
  // Check both the session and the app's entitlement query before observing updates.
  @MainActor
  private static func waitForEmptyStore(
    _ session: SKTestSession, client: StoreKitMobileProClient
  ) async throws {
    var emptySince: ContinuousClock.Instant?
    try await Self.waitForStoreKit("StoreKitTest did not reset the test transaction") {
      let status = try await client.currentEntitlementStatus(
        productID: MobileProProductCatalog.productID)
      guard session.allTransactions().isEmpty && status == .notEntitled else {
        session.clearTransactions()
        emptySince = nil
        return false
      }
      if let emptySince {
        return ContinuousClock.now - emptySince >= .milliseconds(250)
      }
      emptySince = .now
      return false
    }
  }

  private static func makeStore() throws -> (PurePTStore, InMemoryCredentialStore) {
    let defaults = try #require(IsolatedDefaults(suiteName: nil))
    let credentials = InMemoryCredentialStore()
    return (PurePTStore(userDefaults: defaults, credentialStore: credentials), credentials)
  }

  private static func makeMirror() throws -> MobileProEntitlementMirror {
    let defaults = try #require(IsolatedDefaults(suiteName: nil))
    return MobileProEntitlementMirror(defaultsBox: UserDefaultsBox(defaults))
  }

  @Test("Legacy launch flags and stored test tiers cannot grant Mobile Pro")
  @MainActor
  func testLegacyTestTierIgnored() throws {
    let host = MobileAppEnvironment.live(
      processArguments: ["--mobile-pro"], environment: ["PUREPT_MOBILE_PRO": "1"],
      groupContainer: { _ in nil })
    #expect(host.proStoreClient is StoreKitMobileProClient)
    #expect(!host.usesStubBackendByDefault)

    let defaults = try #require(IsolatedDefaults(suiteName: nil))
    defaults.set(MobilePurchaseState.pro.rawValue, forKey: "PurePT.mobileTestEntitlement")
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let model = MobileShellModel(environment: .stub(store: store))
    #expect(model.purchaseState == .free)
    #expect(!model.hasProAccess)
    #expect(!model.switchToCombinedView())
  }

  @Test("The live host mirrors Pro only when its App Group container is accessible")
  func testLiveHostMirror() throws {
    let mirror = try Self.makeMirror()
    let group = PurePTStore.sharedAppGroupIdentifier
    for accessible in [false, true] {
      let host = MobileAppEnvironment.live(
        processArguments: [],
        environment: [:],
        groupContainer: { identifier in
          #expect(identifier == group)
          return accessible ? URL(fileURLWithPath: "/mock-group") : nil
        },
        makeMirror: { identifier in
          #expect(identifier == group)
          return mirror
        }
      )
      host.sharedEntitlementMirror.saveSnapshot(.defaultFree)
      #expect((mirror.loadSnapshot() != nil) == accessible)
      mirror.clearSnapshot()
    }
  }

  @Test("StoreKit 2 loads localized pricing for US and China storefronts")
  @MainActor
  func testLocalizedStorefrontPricing() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    session.storefront = "USA"
    session.locale = Locale(identifier: "en_US")

    let (store, _) = try Self.makeStore()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: StoreKitMobileProClient()
    )
    await controller.loadProduct()
    let usProduct = try #require(controller.product)
    #expect(usProduct.id == MobileProProductCatalog.productID)
    #expect(usProduct.price == MobileProProductCatalog.unitedStatesPricing.launchPrice)
    #expect(usProduct.displayPrice.contains("2.99"))

    session.storefront = "CHN"
    session.locale = Locale(identifier: "zh_CN")
    await controller.loadProduct()
    let cnProduct = try #require(controller.product)
    #expect(cnProduct.id == MobileProProductCatalog.productID)
    #expect(!cnProduct.displayPrice.isEmpty)
  }

  @Test("Purchase, reinstall restore, and standard price change honor launch purchase")
  @MainActor
  func testPurchaseRestoreAndPriceChange() async throws {
    let session = try Self.makeSession(configName: "PurePTMobile")
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }

    let (store, _) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: StoreKitMobileProClient(),
      sharedMirror: mirror
    )
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await controller.loadProduct()
    #expect(controller.product?.displayPrice.contains("2.99") == true)

    await controller.purchase()
    #expect(controller.isProUnlocked)
    #expect(controller.feedback == .purchased)
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)

    // Simulate reinstall / iPad restore with fresh local store and mirror.
    let (freshStore, _) = try Self.makeStore()
    let freshMirror = try Self.makeMirror()
    let restored = MobileProEntitlementController(
      store: freshStore,
      storeClient: StoreKitMobileProClient(),
      sharedMirror: freshMirror
    )
    #expect(!restored.isProUnlocked)
    await restored.restorePurchases()
    #expect(restored.isProUnlocked)
    #expect(restored.feedback == .restored)
    #expect(freshMirror.loadSnapshot()?.isProUnlocked == true)

    // Verify standard price configuration updates displayPrice while honoring the launch purchase.
    let standardURL = try Self.configURL(named: "PurePTMobileStandardPrice")
    let standardSession = try SKTestSession(contentsOf: standardURL)
    standardSession.disableDialogs = true
    defer {
      standardSession.clearTransactions()
      standardSession.resetToDefaultState()
    }
    let afterPriceChange = MobileProEntitlementController(
      store: freshStore,
      storeClient: StoreKitMobileProClient(),
      sharedMirror: freshMirror
    )
    await afterPriceChange.loadProduct()
    await afterPriceChange.refreshEntitlements()
    #expect(afterPriceChange.product?.displayPrice.contains("5.99") == true)
    #expect(afterPriceChange.isProUnlocked)
  }

  @Test("A changed StoreKit price requires a new tap before checkout")
  @MainActor
  func testChangedPriceRequiresConfirmation() async throws {
    let session = try Self.makeSession()
    defer { session.clearTransactions() }
    let (store, _) = try Self.makeStore()
    let controller = MobileProEntitlementController(
      store: store, storeClient: StoreKitMobileProClient()
    )
    await controller.loadProduct()
    #expect(controller.product?.displayPrice.contains("2.99") == true)
    let standard = try Self.makeSession(configName: "PurePTMobileStandardPrice")
    defer { standard.clearTransactions() }
    await controller.purchase()
    #expect(!controller.isProUnlocked)
    #expect(controller.product?.displayPrice.contains("5.99") == true)
    #expect(standard.allTransactions().isEmpty)
    await controller.purchase()
    #expect(controller.isProUnlocked)
  }

  @Test("Ask to Buy pending purchase unlocks only after approval")
  @MainActor
  func testAskToBuyPendingApproval() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    let client = StoreKitMobileProClient()
    try await Self.waitForEmptyStore(session, client: client)
    session.askToBuyEnabled = true

    let (store, _) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: client,
      sharedMirror: mirror
    )
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    await controller.purchase()
    #expect(controller.snapshot.isPendingApproval)
    #expect(!controller.isProUnlocked)
    #expect(mirror.loadSnapshot()?.isProUnlocked != true)

    let requests = session.allTransactions()
    try #require(requests.count == 1)
    let pendingTx = try #require(requests.first)
    try #require(pendingTx.productIdentifier == MobileProProductCatalog.productID)
    try #require(pendingTx.pendingAskToBuyConfirmation)
    try #require(pendingTx.state == .deferred)
    try session.approveAskToBuyTransaction(identifier: pendingTx.identifier)
    try await Self.waitForStoreKit("No verified update for the approved purchase") {
      controller.isProUnlocked
    }
    #expect(controller.isProUnlocked)
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)
  }

  @Test("Ask to Buy decline preserves Free and allows retrying purchase")
  @MainActor
  func testAskToBuyDeclineAllowsRetry() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    let client = StoreKitMobileProClient()
    try await Self.waitForEmptyStore(session, client: client)
    session.askToBuyEnabled = true

    let (store, _) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: client,
      sharedMirror: mirror
    )
    var unlockedBeforeRetry = false
    controller.onEntitlementStatusChange = { status in
      if case .pro = status { unlockedBeforeRetry = true }
    }
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    await controller.purchase()
    #expect(controller.snapshot.isPendingApproval)
    #expect(!controller.isProUnlocked)

    let requests = session.allTransactions()
    try #require(requests.count == 1)
    let declinedTx = try #require(requests.first)
    #expect(declinedTx.productIdentifier == MobileProProductCatalog.productID)
    try #require(declinedTx.pendingAskToBuyConfirmation)
    try #require(declinedTx.state == .deferred)
    try session.declineAskToBuyTransaction(identifier: declinedTx.identifier)
    // The test session resolves the Ask to Buy request. Its queue entry can disappear
    // or remain as a failed transaction independently of the pending flag.
    try await Self.waitForStoreKit("StoreKitTest did not finish declining the request") {
      let transactions = session.allTransactions()
      guard let request = transactions.first else { return true }
      try #require(transactions.count == 1)
      try #require(request.identifier == declinedTx.identifier)
      try #require(request.state == .failed || request.state == .deferred)
      return request.state == .failed || !request.pendingAskToBuyConfirmation
    }
    #expect(!controller.isProUnlocked)
    #expect(mirror.loadSnapshot()?.isProUnlocked != true)

    // StoreKitTest can expose the failed stub as a current entitlement or reject
    // a retry with ASDServerErrorDomain 2010. Remove only that failed request.
    // Isolate the simulator-only transaction deletion from the live observer.
    // Resume on the same controller before refreshing or retrying the purchase.
    controller.stopObservingTransactions()
    if session.allTransactions().contains(where: { $0.identifier == declinedTx.identifier }) {
      try session.deleteTransaction(identifier: declinedTx.identifier)
    }
    try #require(session.allTransactions().isEmpty)
    try await Self.waitForEmptyStore(session, client: client)
    controller.startObservingTransactions()
    await controller.refreshEntitlements()
    #expect(!controller.isProUnlocked)
    #expect(mirror.loadSnapshot()?.isProUnlocked != true)
    #expect(!unlockedBeforeRetry)
    controller.onEntitlementStatusChange = nil
    session.askToBuyEnabled = false
    await controller.purchase()
    #expect(controller.isProUnlocked)
    #expect(controller.feedback == .purchased)
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)
    let retried = session.allTransactions()
    try #require(retried.count == 1)
    #expect(retried.first?.productIdentifier == MobileProProductCatalog.productID)
    #expect(retried.first?.state == .purchased)
  }

  @Test("Interrupted purchase recovers via Transaction.updates after issue resolution")
  @MainActor
  func testInterruptedPurchaseRecovery() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    let client = StoreKitMobileProClient()
    try await Self.waitForEmptyStore(session, client: client)
    session.interruptedPurchasesEnabled = true

    let (store, _) = try Self.makeStore()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: client
    )
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    await controller.purchase()
    #expect(!controller.isProUnlocked)

    let tx = try #require(session.allTransactions().first)
    try session.resolveIssueForTransaction(identifier: tx.identifier)
    try await Self.waitForStoreKit("No verified update for the resolved purchase") {
      controller.isProUnlocked
    }
    #expect(controller.isProUnlocked)
  }

  @Test("Refund reports verified revocation separately from offline store unavailability")
  @MainActor
  func testRefundVsOfflineAvailability() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    let (store, _) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: StoreKitMobileProClient(),
      sharedMirror: mirror
    )
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await controller.purchase()
    #expect(controller.isProUnlocked)

    // Simulate offline StoreKit error: must preserve Pro and mark store unavailable.
    try await session.setSimulatedError(
      .generic(.networkError(URLError(.notConnectedToInternet))),
      forAPI: .loadProducts
    )
    await controller.loadProduct()
    #expect(controller.isProUnlocked)
    #expect(!controller.snapshot.isVerifiedRevocation)
    guard case .unavailable = controller.storeAvailability else {
      Issue.record("Expected storeAvailability .unavailable when offline")
      return
    }

    // Clear simulated error and refund the transaction: must transition to verified revocation.
    try await session.setSimulatedError(nil, forAPI: .loadProducts)
    let tx = try #require(session.allTransactions().first)
    try session.refundTransaction(identifier: tx.identifier)
    for _ in 0..<80 where !controller.snapshot.isVerifiedRevocation {
      await controller.refreshEntitlements()
      if controller.snapshot.isVerifiedRevocation {
        break
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(!controller.isProUnlocked)
    #expect(controller.snapshot.isVerifiedRevocation)
    #expect(controller.storeAvailability == .available)
    #expect(mirror.loadSnapshot()?.isVerifiedRevocation == true)
  }

  @Test("A refund followed by a new purchase uses a new transaction")
  @MainActor
  func testRepurchaseAfterRefund() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    let client = StoreKitMobileProClient()
    let productID = MobileProProductCatalog.productID
    guard
      case .verified(let first) = try await client.purchase(
        productID: productID, displayedProduct: nil)
    else {
      Issue.record("Expected a verified purchase")
      return
    }
    let original = try #require(session.allTransactions().first)
    try session.refundTransaction(identifier: original.identifier)
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while true {
      if case .revoked = try await client.currentEntitlementStatus(productID: productID) {
        break
      }
      try #require(clock.now < deadline, "Expected the original purchase to be refunded")
      try await Task.sleep(for: .milliseconds(25))
    }
    guard
      case .verified(let second) = try await client.purchase(
        productID: productID, displayedProduct: nil)
    else {
      Issue.record("Expected a verified repurchase")
      return
    }
    #expect(second.isActiveEntitlement)
    #expect(second.transactionID != first.transactionID)
    #expect(second.purchaseDate > first.purchaseDate)
  }

  @Test("Restoring an account without Pro exits the fleet and persists the chosen Free server")
  @MainActor
  func testRestoreFreeAccountFromCombinedView() async throws {
    let (store, credentials) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let env = MobileAppEnvironment.stub(
      store: store, proStoreClient: StubMobileProStoreClient(restoreResult: .notEntitled),
      sharedEntitlementMirror: mirror)
    let model = MobileShellModel(environment: env)
    defer { model.handleSceneActivity(.background) }
    await model.proEntitlement.purchase()
    for index in 1...2 {
      _ = try await model.saveServer(
        draft: ServerEndpointDraft(
          name: "Server \(index)", host: "192.168.1.\(index)", password: "secret-\(index)"),
        mode: .add, verifyConnection: false
      ).get()
    }
    let first = try #require(model.savedServers.first?.id)
    let current = try #require(model.activeServerID)
    try #require(first != current)
    try #require(model.switchToCombinedView())
    await model.proEntitlement.restorePurchases()
    #expect(model.purchaseState == .free)
    #expect(model.transferScope == .singleServer(current))
    #expect(model.availableImportServers.map(\.id) == [current])
    #expect(mirror.loadSnapshot()?.status == .free)
    #expect(model.needsFreeServerSelection)
    // Confirming the currently active server also consumes the one Free choice.
    #expect(model.switchToServer(id: current))
    #expect(!model.needsFreeServerSelection)
    #expect(!model.switchToServer(id: first))
    let relaunched = MobileShellModel(environment: env)
    defer { relaunched.handleSceneActivity(.background) }
    #expect(!relaunched.switchToCombinedView())
    #expect(!relaunched.switchToServer(id: first))
    #expect(relaunched.activeServerID == current)
    #expect(relaunched.savedServers.map(\.id) == [first, current])
    #expect(credentials.snapshot() == [first: "secret-1", current: "secret-2"])
  }

  @Test("A queued window switch follows the preverified append and its publication")
  @MainActor
  func testWindowSwitchDuringAppend() async throws {
    let (store, _) = try Self.makeStore()
    let model = MobileShellModel(environment: .stub(store: store))
    defer { model.transferBrowser.stopPolling() }
    await model.proEntitlement.purchase()
    let first = try await model.saveServer(
      draft: ServerEndpointDraft(name: "One", host: "192.168.1.11"),
      mode: .add, verifyConnection: false
    ).get().state.profile
    let otherWindow = Task { @MainActor in
      #expect(model.savedServers.count == 2)
      #expect(model.switchToServer(id: first.id))
    }
    let second = try await model.saveServer(
      draft: ServerEndpointDraft(name: "Two", host: "192.168.1.12"), mode: .add,
      verifyConnection: false
    ).get().state.profile
    await otherWindow.value
    #expect(model.savedServers.map { $0.profile.id } == [first.id, second.id])
    #expect(model.savedServer?.profile.id == first.id)
    #expect(store.selectedProfileID() == first.id)
  }

  @Test("Free -> Pro -> Revoked -> Restored preserves profiles and keeps safety ungated")
  @MainActor
  func testMobileShellModelLifecycleAcrossTiers() async throws {
    let (store, credentials) = try Self.makeStore()
    let mirror = try Self.makeMirror()
    let stubClient = StubMobileProStoreClient()
    let env = MobileAppEnvironment.stub(
      backend: StubTorrentBackend(),
      store: store,
      proStoreClient: stubClient,
      sharedEntitlementMirror: mirror
    )
    let model = MobileShellModel(environment: env)
    defer { model.transferBrowser.stopPolling() }

    // On Free, first server succeeds and second server gates to the paywall.
    let firstDraft = ServerEndpointDraft(
      name: "NAS One",
      host: "192.168.1.11",
      password: "secret-one"
    )
    let first = try await model.saveServer(draft: firstDraft, mode: .add).get().state.profile
    let secondDraft = ServerEndpointDraft(
      name: "NAS Two",
      host: "192.168.1.12",
      password: "secret-two"
    )
    let firstWindow = MobileShellNavigationState()
    let secondWindow = MobileShellNavigationState()
    #expect(
      !firstWindow.requestProFeature(.multipleServers, entitlement: model.proEntitlement.snapshot))
    #expect(firstWindow.isPaywallPresented)
    #expect(!secondWindow.isPaywallPresented)
    secondWindow.presentProUpgrade()
    #expect(secondWindow.paywallTriggerFeature == nil)
    secondWindow.dismissProUpgrade()
    #expect(firstWindow.isPaywallPresented)
    #expect(firstWindow.paywallTriggerFeature == .multipleServers)
    firstWindow.dismissProUpgrade()

    // Unlock Pro and add the second server.
    await model.proEntitlement.purchase()
    #expect(model.hasProAccess)
    #expect(
      firstWindow.requestProFeature(.multipleServers, entitlement: model.proEntitlement.snapshot))
    #expect(!firstWindow.isPaywallPresented)
    let editor = ServerEditorPresentation.add
    let probe = await model.testDraftConnection(
      secondDraft, mode: editor.saveMode, expectedProfile: editor.expectedProfile)
    #expect((try? probe.get().serverName) == secondDraft.name)
    #expect(model.savedServer?.profile.id == first.id)
    let second = try await model.saveServer(draft: secondDraft, mode: .add).get().state.profile
    #expect(model.savedServers.count == 2)
    #expect(credentials.snapshot()[first.id] == "secret-one")
    #expect(credentials.snapshot()[second.id] == "secret-two")

    // Revoke Pro: both profiles and credentials survive, user picks one Free server.
    let revokedTx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 1,
      originalTransactionID: 1,
      purchaseDate: Date(timeIntervalSince1970: 1_750_000_000),
      revocationDate: Date(timeIntervalSince1970: 1_750_001_000),
      revocationReason: .other
    )
    model.proEntitlement.startObservingTransactions()
    defer { model.proEntitlement.stopObservingTransactions() }
    try await Self.waitForStoreKit("The stub observer did not subscribe") {
      await stubClient.hasUpdateSubscriber
    }
    await stubClient.emitUpdate(.verified(revokedTx))
    try await Self.waitForStoreKit("The verified refund did not reach the shell") {
      !model.hasProAccess
    }

    #expect(!model.hasProAccess)
    #expect(model.needsFreeServerSelection)
    #expect(model.savedServers.count == 2)
    #expect(model.switchToServer(id: first.id))
    #expect(model.savedServer?.profile.id == first.id)
    #expect(model.makeSafetyGuard().purchaseState == .revokedPro)
    #expect(model.makeSafetyGuard().ptSafeModeEnabled == model.ptSafeModeEnabled)
    #expect(model.proEntitlement.snapshot.hasAccess(to: .manualImport))
    #expect(model.proEntitlement.snapshot.hasAccess(to: .ptSafeMode))
    #expect(model.proEntitlement.snapshot.hasAccess(to: .hitAndRunProtection))
    #expect(credentials.snapshot()[first.id] == "secret-one")
    #expect(credentials.snapshot()[second.id] == "secret-two")
    #expect(!model.needsFreeServerSelection)
    let relaunched = MobileShellModel(environment: env)
    defer { relaunched.transferBrowser.stopPolling() }
    #expect(!relaunched.needsFreeServerSelection)
    #expect(!relaunched.switchToServer(id: second.id))
    #expect(relaunched.savedServer?.profile.id == first.id)
    #expect(store.selectedProfileID() == first.id)

    let activeAtConfirmation = relaunched.activeServerID
    await relaunched.proEntitlement.purchase()
    #expect(relaunched.switchToServer(id: second.id))
    // A different window confirmed removal of the formerly active server.
    #expect(
      !relaunched.removeSavedServer(confirmedID: first.id, expectedActiveID: activeAtConfirmation))
    #expect(credentials.snapshot()[first.id] == "secret-one")
    #expect(relaunched.savedServers.count == 2)
    await relaunched.proEntitlement.refreshEntitlements()
    #expect(relaunched.needsFreeServerSelection)
    #expect(relaunched.switchToServer(id: second.id))
    #expect(!relaunched.needsFreeServerSelection)
  }

  @Test("StoreKit fixtures validate pricing, localizations, and app-bundle isolation")
  func testStoreKitConfigurationFixturesAndBundleIsolation() throws {
    let fixtures: [(name: String, expectedPrice: String)] = [
      ("PurePTMobile", "2.99"),
      ("PurePTMobileStandardPrice", "5.99"),
    ]
    for fixture in fixtures {
      #expect(Bundle.main.url(forResource: fixture.name, withExtension: "storekit") == nil)
      let url = try Self.configURL(named: fixture.name)
      let data = try Data(contentsOf: url)
      let root = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
      )
      let products = try #require(root["products"] as? [[String: Any]])
      #expect(products.count == 1)
      let product = try #require(products.first)
      #expect(product["productID"] as? String == MobileProProductCatalog.productID)
      #expect(product["type"] as? String == "NonConsumable")
      #expect(product["displayPrice"] as? String == fixture.expectedPrice)
      let localizations = try #require(product["localizations"] as? [[String: Any]])
      let locales = Set(localizations.compactMap { $0["locale"] as? String })
      #expect(locales == ["en_US", "es_ES", "zh_CN"])
    }
  }

  // Keep SKTestSession-mutating tests inside this single .serialized suite so parallel
  // Swift Testing suites never race session.clearTransactions().
  @Test("Live StoreKit revocation immediately blocks cold Share Extension")
  @MainActor
  func testLiveStoreKitRevocationBlocksShareExtension() async throws {
    let session = try Self.makeSession()
    defer {
      session.clearTransactions()
      session.resetToDefaultState()
    }
    session.storefront = "USA"
    session.locale = Locale(identifier: "en_US")

    let sharedDefaults = try #require(IsolatedDefaults(suiteName: nil))
    let sharedBox = UserDefaultsBox(sharedDefaults)
    let stateMirror = MobileShareExtensionSharedStateMirror(defaultsBox: sharedBox)
    let entMirror = MobileProEntitlementMirror(defaultsBox: sharedBox)
    let server = ServerProfile(name: "NAS", host: "127.0.0.1", port: 9091, engine: .transmission)
    stateMirror.saveState(
      MobileShareExtensionSharedState(
        servers: [MobileShareServerRecord(from: server)],
        selectedServerID: server.id
      )
    )

    let storeClient = StoreKitMobileProClient()
    let loadEmpty: @Sendable () async -> MobileShareLoadBatch = {
      MobileShareLoadBatch(candidates: [])
    }

    try await Self.waitForEmptyStore(session, client: storeClient)

    let freeCoord = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: storeClient,
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in StubTorrentBackend(profile: profile) },
      inputLoader: loadEmpty
    )
    await freeCoord.load()
    #expect(freeCoord.phase == .proRequired(.freeTier))

    _ = try await storeClient.purchase(
      productID: MobileProProductCatalog.productID,
      displayedProduct: nil
    )
    try await Self.waitForStoreKit("StoreKitTest did not publish purchase") {
      if case .entitled = try await storeClient.currentEntitlementStatus(
        productID: MobileProProductCatalog.productID
      ) {
        return true
      }
      return false
    }

    let proCoord = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: storeClient,
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in StubTorrentBackend(profile: profile) },
      inputLoader: loadEmpty
    )
    await proCoord.load()
    #expect(proCoord.phase == .invalidInput(.empty))
    #expect(entMirror.loadSnapshot()?.isProUnlocked == true)

    let tx = try #require(session.allTransactions().first)
    try session.refundTransaction(identifier: tx.identifier)
    try await Self.waitForStoreKit("StoreKitTest did not publish refund") {
      if case .revoked = try await storeClient.currentEntitlementStatus(
        productID: MobileProProductCatalog.productID
      ) {
        return true
      }
      return false
    }

    let revokedCoord = MobileShareExtensionCoordinator(
      appGroupAccessible: true,
      sharedStateMirror: stateMirror,
      entitlementMirror: entMirror,
      proStoreClient: storeClient,
      credentialStore: InMemoryCredentialStore(),
      backendFactory: { profile in StubTorrentBackend(profile: profile) },
      inputLoader: loadEmpty
    )
    await revokedCoord.load()
    if case .proRequired(.revoked) = revokedCoord.phase {
      #expect(entMirror.loadSnapshot()?.isVerifiedRevocation == true)
    } else {
      Issue.record("Expected proRequired(.revoked), got \(revokedCoord.phase)")
    }
  }

  @Test("Mobile Pro UI and error strings localize across English, Spanish, and Chinese")
  func testMobileProLocalization() {
    let keys = [
      "PurePT Mobile Pro",
      "Upgrade to Pro",
      "View Pro Status",
      "Restore Purchases",
      "Pro Unlocked",
      "Pending Approval",
      "Access Revoked",
      "App Store Unavailable",
      "Included in Mobile Pro",
      "Always Free",
      "Add Another Server",
      "Choose Active Free Server",
      "Unlock Mobile Pro — %@",
      "All %lld Saved Servers Preserved",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          let translated = L10n.string(key)
          if key != "PurePT Mobile Pro" {
            #expect(translated != key, "Untranslated key '\(key)' for \(mode)")
          }
        }
        #expect(L10n.format("Unlock Mobile Pro — %@", "$2.99").contains("$2.99"))
        #expect(L10n.format("All %lld Saved Servers Preserved", 3).contains("3"))
      }
    }
  }
}
