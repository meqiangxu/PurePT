import Foundation
import PurePTCore
import Testing
import os

private actor MockMobileProStoreClient: MobileProStoreClient {
  var product: MobileProStoreProduct
  var loadError: MobileProStoreError?
  var purchaseOutcome: MobileProPurchaseOutcome
  var purchaseError: MobileProStoreError?
  var entitlementResult: MobileProEntitlementCheckResult
  var entitlementError: MobileProStoreError?
  var restoreResult: MobileProEntitlementCheckResult
  var restoreError: MobileProStoreError?

  private var nextEntitlementResult: MobileProEntitlementCheckResult?
  private var refreshGateContinuation: CheckedContinuation<Void, Never>?
  private var refreshEnteredContinuation: CheckedContinuation<Void, Never>?
  private var pauseNextRefresh = false
  private var purchaseGateContinuation: CheckedContinuation<Void, Never>?
  private var purchaseEnteredContinuation: CheckedContinuation<Void, Never>?
  private var pauseNextPurchase = false
  private nonisolated let observers = OSAllocatedUnfairLock(
    initialState: [UUID: AsyncStream<MobileProTransactionUpdate>.Continuation]())

  init(
    product: MobileProStoreProduct = MobileProStoreProduct(
      id: MobileProProductCatalog.productID,
      displayName: "PurePT Mobile Pro",
      description: "Save multiple servers and switch between them.",
      displayPrice: "$2.99",
      price: MobileProProductCatalog.unitedStatesPricing.launchPrice,
      currencyCode: "USD"
    ),
    purchaseOutcome: MobileProPurchaseOutcome = .userCancelled,
    entitlementResult: MobileProEntitlementCheckResult = .notEntitled,
    restoreResult: MobileProEntitlementCheckResult = .notEntitled
  ) {
    self.product = product
    self.purchaseOutcome = purchaseOutcome
    self.entitlementResult = entitlementResult
    self.restoreResult = restoreResult
  }

  func setLoadError(_ error: MobileProStoreError?) {
    loadError = error
  }

  func setPurchaseOutcome(_ outcome: MobileProPurchaseOutcome) {
    purchaseOutcome = outcome
  }

  func setPurchaseError(_ error: MobileProStoreError?) {
    purchaseError = error
  }

  func setEntitlementResult(_ result: MobileProEntitlementCheckResult) {
    entitlementResult = result
  }

  func setEntitlementError(_ error: MobileProStoreError?) {
    entitlementError = error
  }

  func setRestoreResult(_ result: MobileProEntitlementCheckResult) {
    restoreResult = result
  }

  func setRestoreError(_ error: MobileProStoreError?) {
    restoreError = error
  }

  func armRefreshGate(then next: MobileProEntitlementCheckResult? = nil) {
    nextEntitlementResult = next
    pauseNextRefresh = true
  }

  func waitForRefreshEntry() async {
    if refreshGateContinuation != nil { return }
    await withCheckedContinuation { continuation in
      refreshEnteredContinuation = continuation
    }
  }

  func releaseRefreshGate() {
    refreshGateContinuation?.resume()
    refreshGateContinuation = nil
  }

  func armPurchaseGate() {
    pauseNextPurchase = true
  }

  func waitForPurchaseEntry() async {
    if purchaseGateContinuation != nil { return }
    await withCheckedContinuation { continuation in
      purchaseEnteredContinuation = continuation
    }
  }

  func releasePurchaseGate() {
    purchaseGateContinuation?.resume()
    purchaseGateContinuation = nil
  }

  func loadProduct(productID: String) async throws -> MobileProStoreProduct {
    if let loadError { throw loadError }
    return product
  }

  func purchase(
    productID: String, displayedProduct: MobileProStoreProduct?
  ) async throws -> MobileProPurchaseOutcome {
    await pauseActionIfArmed()
    if let purchaseError { throw purchaseError }
    return purchaseOutcome
  }

  private func pauseActionIfArmed() async {
    if pauseNextPurchase {
      pauseNextPurchase = false
      purchaseEnteredContinuation?.resume()
      purchaseEnteredContinuation = nil
      await withCheckedContinuation { continuation in
        purchaseGateContinuation = continuation
      }
    }
  }

  func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
    await pauseActionIfArmed()
    if let restoreError { throw restoreError }
    return restoreResult
  }

  func currentEntitlementStatus(
    productID: String
  ) async throws -> MobileProEntitlementCheckResult {
    if pauseNextRefresh {
      pauseNextRefresh = false
      refreshEnteredContinuation?.resume()
      refreshEnteredContinuation = nil
      await withCheckedContinuation { continuation in
        refreshGateContinuation = continuation
      }
    }
    if let entitlementError { throw entitlementError }
    let result = entitlementResult
    if let nextEntitlementResult {
      entitlementResult = nextEntitlementResult
      self.nextEntitlementResult = nil
    }
    return result
  }

  nonisolated func transactionUpdates(
    productID: String
  ) -> AsyncStream<MobileProTransactionUpdate> {
    let id = UUID()
    return AsyncStream { continuation in
      // Register before returning the stream, so the first update cannot race a Task.
      observers.withLock { $0[id] = continuation }
      continuation.onTermination = { [observers] _ in
        observers.withLock { $0[id] = nil }
      }
    }
  }

  func emit(_ update: MobileProTransactionUpdate) {
    let listeners = observers.withLock { Array($0.values) }
    for continuation in listeners {
      continuation.yield(update)
    }
  }
}

private struct AlwaysOKTransport: RPCTransport {
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = request.url ?? URL(fileURLWithPath: "/")
    let body = Data(
      """
      {"result":"success","arguments":{"version":"4.0.6","rpc-version":17,\
      "dht-enabled":false,"pex-enabled":false,"lpd-enabled":false,\
      "activeTorrentCount":1,"torrentCount":2}}
      """.utf8
    )
    let response = HTTPURLResponse(
      url: url,
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )
    guard let response else {
      throw URLError(.badServerResponse)
    }
    return (body, response)
  }
}

@Suite("Issue #352 Mobile Pro Entitlement & Multi-Server Preservation")
struct Issue352MobileProEntitlementTests {
  // Give each delivery its own bound, independent of time spent in earlier phases.
  @MainActor
  private func waitForDelivery(_ received: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(60)
    while !received() {
      try #require(clock.now < deadline)
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private static func sampleTransaction(
    id: UInt64 = 101,
    originalID: UInt64 = 101,
    revocationDate: Date? = nil,
    reason: MobileProRevocationReason? = nil
  ) -> MobileProTransactionRecord {
    MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: id,
      originalTransactionID: originalID,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000),
      revocationDate: revocationDate,
      revocationReason: reason
    )
  }

  @Test("Pricing catalog, shipped benefits, and single-purchase unlock invariants hold")
  func testCatalogAndUnlockInvariants() {
    #expect(MobileProProductCatalog.productID == "com.purept.ios.pro")
    #expect(MobileProProductCatalog.chinaMainlandPricing.launchPrice == Decimal(18))
    #expect(MobileProProductCatalog.chinaMainlandPricing.standardPrice == Decimal(38))
    #expect(
      MobileProProductCatalog.unitedStatesPricing.launchPrice
        == Decimal(sign: .plus, exponent: -2, significand: 299)
    )
    #expect(
      MobileProProductCatalog.unitedStatesPricing.standardPrice
        == Decimal(sign: .plus, exponent: -2, significand: 599)
    )

    // Only shipped benefits appear on the upgrade screen.
    let shipped = MobileProProductCatalog.shippedBenefits
    #expect(
      shipped == [
        .multipleServers,
        .combinedTransferView,
        .shareExtension,
        .directoryPresetsAndBatchActions,
      ]
    )
    #expect(shipped.allSatisfy { $0.isShippedInCurrentRelease })
    #expect(shipped.allSatisfy { $0.releasePhase == .phase2 })

    let proSnapshot = MobileProEntitlementSnapshot(
      status: .pro(Self.sampleTransaction().unlockRecord),
      lastVerifiedAt: Date()
    )
    for feature in MobileProFeature.allCases {
      #expect(proSnapshot.hasAccess(to: feature))
      #expect(!MobileProEntitlementSnapshot.defaultFree.hasAccess(to: feature))
    }
    for capability in MobileFreeCapability.allCases {
      #expect(MobileProEntitlementSnapshot.defaultFree.hasAccess(to: capability))
      #expect(proSnapshot.hasAccess(to: capability))
    }
  }

  @Test("Offline relaunch and store unavailability preserve Pro without faking revocation")
  @MainActor
  func testOfflineRelaunchPreservesVerifiedPro() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-offline")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let (mirrorDefaults, mirrorSuite) = try CoreTestUserDefaults.makeIsolated(
      scope: "issue352-mirror"
    )
    defer { CoreTestUserDefaults.cleanup(defaults: mirrorDefaults, suiteName: mirrorSuite) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let mirror = MobileProEntitlementMirror(
      defaultsBox: UserDefaultsBox(mirrorDefaults, suiteName: mirrorSuite)
    )
    let client = MockMobileProStoreClient(
      purchaseOutcome: .verified(Self.sampleTransaction(id: 77, originalID: 77))
    )
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: client,
      sharedMirror: mirror
    )

    await controller.purchase()
    #expect(controller.isProUnlocked)
    #expect(controller.feedback == .purchased)
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)

    // Relaunch offline: store throws unavailable for both loadProduct and entitlement check.
    let offlineClient = MockMobileProStoreClient()
    await offlineClient.setLoadError(.storeUnavailable("No internet"))
    await offlineClient.setEntitlementError(.storeUnavailable("No internet"))
    let relaunched = MobileProEntitlementController(
      store: store,
      storeClient: offlineClient,
      sharedMirror: mirror
    )
    #expect(relaunched.isProUnlocked)

    await relaunched.loadProduct()
    await relaunched.refreshEntitlements()
    #expect(relaunched.isProUnlocked)
    #expect(!relaunched.snapshot.isVerifiedRevocation)
    guard case .unavailable = relaunched.storeAvailability else {
      Issue.record("Expected storeAvailability .unavailable, got \(relaunched.storeAvailability)")
      return
    }
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)

    // Offline restore also preserves verified Pro.
    await offlineClient.setRestoreError(.storeUnavailable("Offline"))
    await relaunched.restorePurchases()
    #expect(relaunched.isProUnlocked)
    guard case .storeUnavailable = relaunched.feedback else {
      Issue.record("Expected storeUnavailable feedback, got \(relaunched.feedback)")
      return
    }
  }

  @Test("Pending approval, cancellation, interruption, unverified, and revocation states")
  @MainActor
  func testAllTransactionStatesAndUpdates() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-states")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let (mirrorDefaults, mirrorSuite) = try CoreTestUserDefaults.makeIsolated(
      scope: "issue352-states-mirror"
    )
    defer { CoreTestUserDefaults.cleanup(defaults: mirrorDefaults, suiteName: mirrorSuite) }

    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let mirror = MobileProEntitlementMirror(
      defaultsBox: UserDefaultsBox(mirrorDefaults, suiteName: mirrorSuite)
    )
    let client = MockMobileProStoreClient()
    let controller = MobileProEntitlementController(
      store: store,
      storeClient: client,
      sharedMirror: mirror
    )
    var statusTransitions: [MobileProAccessStatus] = []
    controller.onEntitlementStatusChange = { statusTransitions.append($0) }

    // Cancelled purchase leaves state unchanged.
    await client.setPurchaseOutcome(.userCancelled)
    await controller.purchase()
    #expect(controller.snapshot.status == .free)
    #expect(controller.feedback == .cancelled)

    // Unverified transaction never grants Pro.
    await client.setPurchaseOutcome(.unverified("bad signature"))
    await controller.purchase()
    #expect(!controller.isProUnlocked)
    guard case .failed = controller.feedback else {
      Issue.record("Expected failed feedback for unverified transaction")
      return
    }

    // Interrupted purchase surfaces guidance and awaits transaction update.
    await client.setPurchaseOutcome(.interrupted("network drop"))
    await controller.purchase()
    #expect(!controller.isProUnlocked)
    guard case .failed(let interruptedMsg) = controller.feedback else {
      Issue.record("Expected failed feedback for interrupted purchase")
      return
    }
    #expect(interruptedMsg.contains("interrupted"))

    // Pending approval (Ask to Buy) transitions cleanly via transactionUpdates.
    await client.setPurchaseOutcome(.pending)
    await controller.purchase()
    #expect(controller.snapshot.isPendingApproval)
    #expect(controller.feedback == .pendingApproval)
    #expect(mirror.loadSnapshot()?.isPendingApproval == true)

    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    await client.emit(.verified(Self.sampleTransaction(id: 202, originalID: 202)))
    try await waitForDelivery { controller.isProUnlocked }
    #expect(controller.isProUnlocked)
    #expect(controller.feedback == .purchased)
    #expect(mirror.loadSnapshot()?.isProUnlocked == true)

    // Verified revocation is distinct from store unavailability.
    let revokedTx = Self.sampleTransaction(
      id: 202,
      originalID: 202,
      revocationDate: Date(timeIntervalSince1970: 1_760_100_000),
      reason: .other
    )
    await client.emit(.verified(revokedTx))
    try await waitForDelivery { controller.snapshot.isVerifiedRevocation }
    #expect(!controller.isProUnlocked)
    #expect(controller.snapshot.isVerifiedRevocation)
    #expect(controller.storeAvailability == .available)
    #expect(controller.feedback == .revoked)
    #expect(mirror.loadSnapshot()?.isVerifiedRevocation == true)
    #expect(statusTransitions.count == 3)
  }

  @Test("Stale entitlement refresh cannot overwrite a newer purchase")
  @MainActor
  func testStaleRefreshCannotOverwritePurchase() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-race")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let client = MockMobileProStoreClient(
      purchaseOutcome: .verified(Self.sampleTransaction(id: 500, originalID: 500)),
      entitlementResult: .notEntitled
    )
    let controller = MobileProEntitlementController(store: store, storeClient: client)

    await client.armRefreshGate()
    let refreshTask = Task {
      await controller.refreshEntitlements()
    }
    await client.waitForRefreshEntry()

    await controller.purchase()
    #expect(controller.isProUnlocked)

    await client.releaseRefreshGate()
    await refreshTask.value

    #expect(controller.isProUnlocked)
  }

  @Test("Refresh begun during purchase or restore cannot undo success", arguments: [false, true])
  @MainActor
  func testOverlappingRefresh(restore: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-overlap")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let client = MockMobileProStoreClient(
      purchaseOutcome: .verified(Self.sampleTransaction()),
      restoreResult: .entitled(Self.sampleTransaction())
    )
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await client.armPurchaseGate()
    let action = Task {
      if restore {
        await controller.restorePurchases()
      } else {
        await controller.purchase()
      }
    }
    await client.waitForPurchaseEntry()
    await client.armRefreshGate()
    let refresh = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.releasePurchaseGate()
    await action.value
    #expect(controller.isProUnlocked)
    await client.releaseRefreshGate()
    await refresh.value
    #expect(controller.isProUnlocked)
    #expect(store.loadMobileProEntitlementSnapshot()?.isProUnlocked == true)
  }

  @Test("Appending a profile finishes interrupted replacement cleanup first")
  func testAppendAfterInterruptedReplacement() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-cleanup")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(store: store)
    let draft = ServerEndpointDraft(name: "NAS", host: "192.168.1.10", password: "original")
    let original = try await controller.saveServer(
      draft: draft, mode: .add, verifyConnection: false
    ).get().state.profile
    let abandoned = UUID()
    try credentials.savePassword("abandoned", for: abandoned)
    defaults.set(
      [original.id.uuidString, abandoned.uuidString],
      forKey: "PurePT.pendingReplacementCredential"
    )
    let added = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "Other", host: "192.168.1.11"),
      mode: .add, verifyConnection: false, allowMultipleProfiles: true
    ).get().state.profile
    #expect(credentials.snapshot()[abandoned] == nil)
    #expect(defaults.object(forKey: "PurePT.pendingReplacementCredential") == nil)
    try controller.removeServer(id: added.id)
    #expect(credentials.snapshot()[original.id] == "original")
  }

  enum EntitlementAction: CaseIterable, Sendable {
    case purchase, restore, refresh
  }

  @Test(
    "An unsuccessful action cannot discard a verified refresh",
    arguments: [MobileProStoreError.userCancelled, .storeUnavailable("offline")])
  @MainActor
  func testCancelledActionPreservesRefresh(error: MobileProStoreError) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-cancel")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let active = Self.sampleTransaction()
    let client = MockMobileProStoreClient(entitlementResult: .entitled(active))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await client.setPurchaseError(error)
    await client.armRefreshGate()
    let unlock = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await controller.purchase()
    await client.releaseRefreshGate()
    await unlock.value
    #expect(controller.isProUnlocked)

    let refund = Self.sampleTransaction(revocationDate: Date()).revocationRecord()
    await client.setEntitlementResult(.revoked(refund))
    await client.setRestoreError(error)
    await client.armRefreshGate()
    let revoke = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.armPurchaseGate()
    let sync = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await client.releaseRefreshGate()
    await revoke.value
    await client.releasePurchaseGate()
    await sync.value
    #expect(controller.snapshot.status == .revoked(refund))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test(
    "A late refund cannot undo a later purchase of the same product",
    arguments: EntitlementAction.allCases)
  @MainActor
  func testDelayedRefundAfterRepurchase(actionKind: EntitlementAction) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-repurchase")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date(timeIntervalSince1970: 1_760_000_100))
    let repurchase = MobileProTransactionRecord(
      productID: refund.productID, transactionID: 202, originalTransactionID: 202,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_200))
    let client = MockMobileProStoreClient(
      purchaseOutcome: .verified(repurchase), entitlementResult: .entitled(repurchase),
      restoreResult: .entitled(repurchase))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    // Deliver the old refund while the verified result is still in flight.
    if actionKind == .refresh {
      await client.armRefreshGate()
    } else {
      await client.armPurchaseGate()
    }
    let action = Task {
      switch actionKind {
      case .purchase: await controller.purchase()
      case .refresh: await controller.refreshEntitlements()
      case .restore: await controller.restorePurchases()
      }
    }
    if actionKind == .refresh {
      await client.waitForRefreshEntry()
    } else {
      await client.waitForPurchaseEntry()
    }
    await client.emit(.verified(refund))
    try await waitForDelivery { controller.snapshot.isVerifiedRevocation }
    #expect(controller.snapshot.isVerifiedRevocation)
    await client.releasePurchaseGate()
    await client.releaseRefreshGate()
    await action.value
    #expect(controller.snapshot.status == .pro(repurchase.unlockRecord))
    if actionKind == .restore { #expect(controller.feedback == .restored) }

    // A subsequent unverified event is a FIFO marker that the replay was consumed.
    await client.emit(.verified(refund))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }
    #expect(controller.snapshot.status == .pro(repurchase.unlockRecord))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)

    let currentRefund = MobileProTransactionRecord(
      productID: repurchase.productID, transactionID: repurchase.transactionID,
      originalTransactionID: repurchase.originalTransactionID,
      purchaseDate: repurchase.purchaseDate,
      revocationDate: Date(timeIntervalSince1970: 1_760_000_300))
    await client.armRefreshGate()
    let stale = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.emit(.verified(currentRefund))
    try await waitForDelivery { controller.feedback == .revoked }
    #expect(controller.snapshot.status == .revoked(currentRefund.revocationRecord()))
    await client.emit(.verified(refund))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }
    await client.releaseRefreshGate()
    await stale.value
    #expect(controller.snapshot.status == .revoked(currentRefund.revocationRecord()))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test(
    "Cached Pro returned during sync cannot override the new account", arguments: [true, false])
  @MainActor
  func testCachedAccountDuringSync(replay: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-sync")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(
      revocationDate: Date(timeIntervalSince1970: 1_760_000_100)
    ).revocationRecord()
    let active = MobileProTransactionRecord(
      productID: refund.productID, transactionID: 202, originalTransactionID: 202,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_200))
    let client = MockMobileProStoreClient(
      entitlementResult: .entitled(active), restoreResult: .revoked(refund))
    let (shared, sharedName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-sync-mirror")
    defer { CoreTestUserDefaults.cleanup(defaults: shared, suiteName: sharedName) }
    let mirror = MobileProEntitlementMirror(
      defaultsBox: UserDefaultsBox(shared, suiteName: sharedName))
    let controller = MobileProEntitlementController(
      store: store, storeClient: client, sharedMirror: mirror)
    await controller.refreshEntitlements()
    #expect(controller.isProUnlocked)
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await client.armPurchaseGate()
    let restore = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await controller.refreshEntitlements()
    if replay {
      await client.emit(.verified(active))
      await client.emit(.unverified("marker"))
      try await waitForDelivery {
        if case .failed = controller.feedback { return true }
        return false
      }
    }
    await client.releasePurchaseGate()
    await restore.value
    #expect(controller.snapshot.status == .revoked(refund))
    #expect(mirror.loadSnapshot() == controller.snapshot)
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test(
    "A replayed refund during sync cannot revive another account's stale entitlement",
    arguments: [true, false])
  @MainActor
  func testRefundDuringAccountSync(refreshFinishesFirst: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-sync-refund")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date(timeIntervalSince1970: 1_760_000_100))
    let cached = MobileProTransactionRecord(
      productID: refund.productID, transactionID: 202, originalTransactionID: 202,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_200))
    let client = MockMobileProStoreClient(
      entitlementResult: .entitled(cached), restoreResult: .revoked(refund.revocationRecord()))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    var unlocked = false
    controller.onEntitlementStatusChange = { if case .pro = $0 { unlocked = true } }
    await client.armPurchaseGate()
    let restore = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await client.armRefreshGate()
    let refresh = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    if refreshFinishesFirst {
      await client.releaseRefreshGate()
      await refresh.value
    }
    await client.emit(.verified(refund))
    try await waitForDelivery { controller.snapshot.isVerifiedRevocation }
    await client.releasePurchaseGate()
    await restore.value
    if !refreshFinishesFirst {
      await client.releaseRefreshGate()
      await refresh.value
    }
    #expect(!unlocked)
    #expect(controller.snapshot.status == .revoked(refund.revocationRecord()))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test("An explicit sync invalidates older checks, but cannot undo a concurrent repurchase")
  @MainActor
  func testConcurrentRestoreRefund() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-sync")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(
      revocationDate: Date(timeIntervalSince1970: 1_760_000_100)
    ).revocationRecord()
    let active = MobileProTransactionRecord(
      productID: refund.productID, transactionID: 202, originalTransactionID: 202,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_200))
    let client = MockMobileProStoreClient(
      entitlementResult: .entitled(active), restoreResult: .revoked(refund))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await client.armRefreshGate()
    let refresh = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await controller.restorePurchases()
    await client.releaseRefreshGate()
    await refresh.value
    #expect(controller.snapshot.status == .revoked(refund))

    // A check started before sync can still finish inside it with the old account's data.
    await client.armRefreshGate()
    let cached = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.armPurchaseGate()
    let sync = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await client.releaseRefreshGate()
    await cached.value
    #expect(controller.snapshot.status == .revoked(refund))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
    await client.releasePurchaseGate()
    await sync.value
    #expect(controller.snapshot.status == .revoked(refund))

    // A silent read alone cannot prove a new purchase across account sync.
    // A verified transaction update can.
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await client.armPurchaseGate()
    let restore = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await controller.refreshEntitlements()
    #expect(controller.snapshot.status == .revoked(refund))
    await client.emit(.verified(active))
    try await waitForDelivery { controller.isProUnlocked }
    await client.releasePurchaseGate()
    await restore.value
    #expect(controller.snapshot.status == .pro(active.unlockRecord))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test("A silent recheck of an existing refund does not suppress repurchase feedback")
  @MainActor
  func testRepeatedRefundWhilePending() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-pending")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date()).revocationRecord()
    let client = MockMobileProStoreClient(
      purchaseOutcome: .pending, entitlementResult: .revoked(refund))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    await client.armPurchaseGate()
    let purchase = Task { await controller.purchase() }
    await client.waitForPurchaseEntry()
    await controller.refreshEntitlements()
    await client.releasePurchaseGate()
    await purchase.value
    #expect(controller.snapshot.status == .pendingApproval)
    #expect(controller.feedback == .pendingApproval)
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)

    await client.armRefreshGate()
    let cached = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await controller.purchase()
    await client.releaseRefreshGate()
    await cached.value
    #expect(controller.snapshot.status == .pendingApproval)
    #expect(controller.feedback == .pendingApproval)
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test("Server picker names are redacted without changing stored profiles")
  func testServerPickerNames() {
    let url = "https://tracker.invalid/announce?token=sensitive-value"
    let profile = ServerProfile(name: url)
    let saved = SavedServerState(profile: profile, hasStoredPassword: false)
    #expect(!saved.redactedName.contains("sensitive-value"))
    #expect(saved.profile.name == url)
    let other = ServerProfile(name: "Office secret-value", password: "secret-value")
    #expect(
      !SavedServerState(profile: other, hasStoredPassword: true).redactedName.contains(
        "secret-value"))
    let plain = ServerProfile(name: "Office")
    #expect(SavedServerState(profile: plain, hasStoredPassword: false).redactedName == "Office")
  }

  @Test("An old refund does not replace a pending repurchase after relaunch")
  @MainActor
  func testPendingRefundHistory() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(
      scope: "issue352-pending-history")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let old = Self.sampleTransaction(revocationDate: Date())
    let client = MockMobileProStoreClient(
      purchaseOutcome: .pending, entitlementResult: .revoked(old.revocationRecord()))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    await controller.purchase()
    await controller.refreshEntitlements()
    #expect(controller.snapshot.isPendingApproval)
    #expect(controller.feedback == .pendingApproval)

    let relaunched = MobileProEntitlementController(store: store, storeClient: client)
    await relaunched.refreshEntitlements()
    #expect(relaunched.snapshot.isPendingApproval)
    relaunched.startObservingTransactions()
    defer { relaunched.stopObservingTransactions() }
    await client.emit(.verified(old))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = relaunched.feedback { return true }
      return false
    }
    #expect(relaunched.snapshot.isPendingApproval)
    let next = Self.sampleTransaction(id: 333, originalID: 333, revocationDate: Date())
    await client.setEntitlementResult(.revoked(next.revocationRecord()))
    await relaunched.refreshEntitlements()
    #expect(relaunched.snapshot.status == .revoked(next.revocationRecord()))
  }

  @Test(
    "Conflicting updates invalidate old reads and recheck a possible refund reversal",
    arguments: [true, false])
  @MainActor
  func testRefundConflictDuringRefresh(reversal: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-conflict")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date())
    let active = Self.sampleTransaction()
    let client = MockMobileProStoreClient(
      purchaseOutcome: .pending, entitlementResult: .revoked(refund.revocationRecord()))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    var unlocked = false
    controller.onEntitlementStatusChange = { if case .pro = $0 { unlocked = true } }
    if reversal {
      await client.armRefreshGate(then: .entitled(active))
    } else {
      await controller.purchase()
      await client.setEntitlementResult(.entitled(active))
      await client.armRefreshGate(then: .revoked(refund.revocationRecord()))
    }
    let read = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.emit(.verified(reversal ? active : refund))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }
    await client.releaseRefreshGate()
    await read.value
    #expect(unlocked == reversal)
    #expect(controller.snapshot.status == (reversal ? .pro(active.unlockRecord) : .pendingApproval))
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test("An active replay needs current confirmation after a verified refund")
  @MainActor
  func testActiveReplayAfterRefund() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-replay")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date()).revocationRecord()
    let active = Self.sampleTransaction()
    let client = MockMobileProStoreClient(entitlementResult: .revoked(refund))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    var unlocked = false
    controller.onEntitlementStatusChange = { if case .pro = $0 { unlocked = true } }
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await client.emit(.verified(active))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }
    #expect(!unlocked)
    #expect(controller.snapshot.status == .revoked(refund))
    #expect(store.loadMobileProEntitlementSnapshot()?.isVerifiedRevocation == true)

    await client.setEntitlementResult(.entitled(active))
    await controller.refreshEntitlements()
    #expect(controller.snapshot.status == .pro(active.unlockRecord))
  }

  @Test(
    "Restore accepts a different paid account regardless of another account's refund date",
    arguments: [true, false])
  @MainActor
  func testRestoringOlderPaidAccount(sameTransaction: Bool) async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-older")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let old = Self.sampleTransaction(revocationDate: Date(timeIntervalSince1970: 1_760_000_300))
    let id: UInt64 = sameTransaction ? old.transactionID : 222
    let active = Self.sampleTransaction(id: id, originalID: id)
    let client = MockMobileProStoreClient(
      entitlementResult: .revoked(old.revocationRecord()), restoreResult: .entitled(active))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }
    await client.armPurchaseGate()
    let restore = Task { await controller.restorePurchases() }
    await client.waitForPurchaseEntry()
    await client.emit(.verified(old))
    await client.emit(.unverified("marker"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }
    await client.releasePurchaseGate()
    await restore.value
    if sameTransaction {
      #expect(controller.snapshot.status == .revoked(old.revocationRecord()))
    } else {
      #expect(controller.snapshot.status == .pro(active.unlockRecord))
      #expect(controller.feedback == .restored)
    }
    #expect(store.loadMobileProEntitlementSnapshot() == controller.snapshot)
  }

  @Test("Re-reading a refund does not replace a changed-price warning")
  @MainActor
  func testDeferredRefreshAfterChangedPrice() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-price")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let refund = Self.sampleTransaction(revocationDate: Date()).revocationRecord()
    let client = MockMobileProStoreClient(entitlementResult: .revoked(refund))
    let controller = MobileProEntitlementController(store: store, storeClient: client)
    await controller.refreshEntitlements()
    let quote = await client.product
    await client.setPurchaseOutcome(.priceChanged(quote))
    await client.armRefreshGate()
    let refresh = Task { await controller.refreshEntitlements() }
    await client.waitForRefreshEntry()
    await client.armPurchaseGate()
    let purchase = Task { await controller.purchase() }
    await client.waitForPurchaseEntry()
    await client.releaseRefreshGate()
    await refresh.value
    await client.releasePurchaseGate()
    await purchase.value
    #expect(controller.snapshot.status == .revoked(refund))
    #expect(controller.product == quote)
    guard case .failed = controller.feedback else {
      Issue.record("The changed price must be reviewed before buying")
      return
    }
  }

  @Test("Restore handles entitled, nothing found, cancelled, and revoked")
  @MainActor
  func testRestoreOutcomes() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-restore")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let client = MockMobileProStoreClient(restoreResult: .notEntitled)
    let controller = MobileProEntitlementController(store: store, storeClient: client)

    await controller.restorePurchases()
    #expect(!controller.isProUnlocked)
    #expect(controller.feedback == .restoreNothingFound)

    await client.setRestoreError(.userCancelled)
    await controller.restorePurchases()
    #expect(controller.feedback == .cancelled)

    await client.setRestoreError(nil)
    await client.setRestoreResult(.entitled(Self.sampleTransaction(id: 88, originalID: 88)))
    await controller.restorePurchases()
    #expect(controller.isProUnlocked)
    #expect(controller.feedback == .restored)

    let revokedRecord = Self.sampleTransaction(
      id: 88,
      originalID: 88,
      revocationDate: Date(timeIntervalSince1970: 1_760_200_000),
      reason: .developerIssue
    ).revocationRecord()
    await client.setRestoreResult(.revoked(revokedRecord))
    await controller.restorePurchases()
    #expect(!controller.isProUnlocked)
    #expect(controller.snapshot.isVerifiedRevocation)
    #expect(controller.feedback == .revoked)
  }

  @Test("Multi-server preservation across add, edit, selection, and safety parity")
  func testMultiServerPersistenceAndSafetyParity() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-servers")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(
      store: store,
      transportFactory: { _ in AlwaysOKTransport() }
    )

    let firstDraft = ServerEndpointDraft(
      name: "Home NAS",
      engine: .transmission,
      host: "192.168.1.10",
      portText: "9091",
      basePath: "/transmission/rpc",
      username: "admin",
      password: "first-password"
    )
    let first = try await controller.saveServer(draft: firstDraft, mode: .add).get().state.profile

    let secondDraft = ServerEndpointDraft(
      name: "Seedbox",
      engine: .transmission,
      host: "192.168.1.20",
      portText: "9091",
      basePath: "/transmission/rpc",
      username: "seed",
      password: "second-password"
    )
    let second = try await controller.saveServer(
      draft: secondDraft, mode: .add, allowMultipleProfiles: true
    ).get().state.profile

    guard case .loaded(let both) = controller.loadAllServers(), let active = both.activeServer
    else {
      Issue.record("Expected both saved servers to load")
      return
    }
    #expect(both.servers.count == 2)
    #expect(active.profile.id == second.id)
    #expect(credentials.snapshot()[first.id] == "first-password")
    #expect(credentials.snapshot()[second.id] == "second-password")

    // Switch back to first server and edit it; second server and password must remain untouched.
    try controller.selectActiveServer(id: first.id)
    guard case .loaded(let switched) = controller.loadSavedServer() else {
      Issue.record("Expected selected server to load")
      return
    }
    #expect(switched.profile.id == first.id)

    var editedDraft = ServerEndpointDraft(editing: switched.profile, hasStoredPassword: true)
    editedDraft.name = "Home NAS Renamed"
    editedDraft.credentialMode = .replace
    editedDraft.password = "first-updated"
    let edited = try await controller.saveServer(
      draft: editedDraft,
      mode: .edit(existingID: first.id),
      existingProfile: switched.profile
    ).get().state.profile
    #expect(edited.name == "Home NAS Renamed")

    guard case .loaded(let afterEdit) = controller.loadAllServers(),
      let activeAfterEdit = afterEdit.activeServer
    else {
      Issue.record("Expected both profiles after editing active server")
      return
    }
    #expect(activeAfterEdit.profile.id == first.id)
    #expect(afterEdit.servers.count == 2)
    #expect(credentials.snapshot()[first.id] == "first-updated")
    #expect(credentials.snapshot()[second.id] == "second-password")

    // Safety guard stays identical across free, pro, and revokedPro.
    let freeGuard = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .free)
    let proGuard = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .pro)
    let revokedGuard = MobileSafetyGuard(ptSafeModeEnabled: true, purchaseState: .revokedPro)
    #expect(freeGuard.ptSafeModeEnabled == proGuard.ptSafeModeEnabled)
    #expect(proGuard.ptSafeModeEnabled == revokedGuard.ptSafeModeEnabled)
    #expect(freeGuard.hitAndRunPolicy == revokedGuard.hitAndRunPolicy)
  }

  @Test("Extension entitlement mirror stays credential-free and honors disabled default")
  func testEntitlementMirrorBehavior() throws {
    let disabled = MobileProEntitlementMirror.liveAppGroup(
      environment: [:],
      infoDictionary: [:],
      entitledGroups: []
    )
    disabled.saveSnapshot(
      MobileProEntitlementSnapshot(
        status: .pro(Self.sampleTransaction().unlockRecord),
        lastVerifiedAt: Date()
      )
    )
    #expect(disabled.loadSnapshot() == nil)

    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-env")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let mirror = MobileProEntitlementMirror(
      defaultsBox: UserDefaultsBox(defaults, suiteName: suiteName)
    )
    let snapshot = MobileProEntitlementSnapshot(
      status: .pro(Self.sampleTransaction(id: 999, originalID: 999).unlockRecord),
      lastVerifiedAt: Date(timeIntervalSince1970: 1_760_300_000)
    )
    mirror.saveSnapshot(snapshot)
    let rawData = try #require(
      defaults.data(forKey: AppPersistenceKeys.mobileProEntitlementSnapshot))
    let rawJSON = try #require(String(data: rawData, encoding: .utf8))
    #expect(!rawJSON.contains("password"))
    #expect(!rawJSON.contains("passkey"))
    #expect(mirror.loadSnapshot() == snapshot)
  }

  @Test("Unrelated, unverified, and upgraded updates do not drop purchases or fake revocation")
  @MainActor
  func testUnrelatedAndUpgradedTransactionHandling() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-edge")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let client = MockMobileProStoreClient(
      purchaseOutcome: .verified(Self.sampleTransaction(id: 777, originalID: 777))
    )
    let controller = MobileProEntitlementController(store: store, storeClient: client)

    // Rapid stop/start should keep observing cleanly without duplicate/stuck flags.
    controller.startObservingTransactions()
    controller.stopObservingTransactions()
    controller.startObservingTransactions()
    defer { controller.stopObservingTransactions() }

    // Gate purchase so unrelated and unverified updates arrive mid-flight.
    await client.armPurchaseGate()
    let purchaseTask = Task {
      await controller.purchase()
    }
    await client.waitForPurchaseEntry()

    let unrelatedTx = MobileProTransactionRecord(
      productID: "com.other.product",
      transactionID: 1,
      originalTransactionID: 1,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000)
    )
    let upgradedTx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 2,
      originalTransactionID: 2,
      purchaseDate: Date(timeIntervalSince1970: 1_760_000_000),
      isUpgraded: true
    )
    await client.emit(.verified(unrelatedTx))
    await client.emit(.verified(upgradedTx))
    await client.emit(.unverified("signature mismatch"))
    try await waitForDelivery {
      if case .failed = controller.feedback { return true }
      return false
    }

    await client.releasePurchaseGate()
    await purchaseTask.value

    // Explicit purchase result must survive and never be misclassified as revoked.
    #expect(controller.isProUnlocked)
    #expect(!controller.snapshot.isVerifiedRevocation)
    #expect(controller.feedback == .purchased)

    // Direct upgraded-only purchase return also must not fabricate a revocation.
    await client.setPurchaseOutcome(.verified(upgradedTx))
    await controller.purchase()
    #expect(controller.isProUnlocked)
    #expect(!controller.snapshot.isVerifiedRevocation)
  }

  @Test("Multi-server deletion cleans up journal and recovers interrupted removal cleanly")
  func testMultiServerRemovalRecovery() async throws {
    let (defaults, suiteName) = try CoreTestUserDefaults.makeIsolated(scope: "issue352-del-rec")
    defer { CoreTestUserDefaults.cleanup(defaults: defaults, suiteName: suiteName) }
    let credentials = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentials)
    let controller = SingleServerProfileController(
      store: store,
      transportFactory: { _ in AlwaysOKTransport() }
    )
    let first = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "One", host: "192.168.1.1", password: "p1"),
      mode: .add
    ).get().state.profile
    let second = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "Two", host: "192.168.1.2", password: "p2"),
      mode: .add, allowMultipleProfiles: true
    ).get().state.profile

    try controller.removeServer(id: second.id)
    guard case .loaded(let afterRemoval) = controller.loadAllServers(),
      let active = afterRemoval.activeServer
    else {
      Issue.record("Expected remaining profile after removing second server")
      return
    }
    #expect(afterRemoval.servers.count == 1)
    #expect(active.profile.id == first.id)
    #expect(credentials.snapshot()[first.id] == "p1")
    #expect(credentials.snapshot()[second.id] == nil)

    // Simulate an interrupted multi-server removal (credential deleted before metadata save).
    let third = try await controller.saveServer(
      draft: ServerEndpointDraft(name: "Three", host: "192.168.1.3", password: "p3"),
      mode: .add, allowMultipleProfiles: true
    ).get().state.profile
    try credentials.deletePassword(for: third.id)
    defaults.set(
      Data(#"{"remove":{"_0":"\#(third.id.uuidString)"}}"#.utf8),
      forKey: "PurePT.pendingServerMembership"
    )
    guard
      case .loaded(let recovered) = controller.loadAllServers(),
      let recoveredActive = recovered.activeServer
    else {
      Issue.record("Expected recovery to preserve first profile")
      return
    }
    #expect(recovered.servers.count == 1)
    #expect(recoveredActive.profile.id == first.id)
    #expect(credentials.snapshot()[first.id] == "p1")
    #expect(credentials.snapshot()[third.id] == nil)
    #expect(defaults.object(forKey: "PurePT.pendingServerMembership") == nil)
  }
}
