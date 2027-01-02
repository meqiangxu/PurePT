import Foundation
import PurePTCore
import PurePTFoundationModels
import SwiftUI
import Testing

@testable import PurePTMobile

/// Tests for Ask PurePT result cards, Pro gating, accessibility, and fallbacks (#399).
@Suite("Issue #399 Mobile Ask PurePT")
@MainActor
struct Issue399MobileAskPurePTTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_001_000)

  private struct UnavailableTestModel: AskPurePTLocalModelProtocol {
    let reason: AskPurePTLocalModelUnavailableReason
    var modelName: String { "unavailable-test" }
    var availability: AskPurePTLocalModelAvailability { .unavailable(reason) }

    func planToolCall(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) async throws -> AskPurePTLocalToolPlan {
      .unsupported(reason: "Should not be invoked when unavailable.")
    }

    func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
      ""
    }
  }

  private final class ControllableStoreClient: MobileProStoreClient, @unchecked Sendable {
    private let lock = NSLock()
    var product: MobileProStoreProduct = MobileProStoreProduct(
      id: MobileProProductCatalog.productID,
      displayName: "PurePT Mobile Pro",
      description: "One-time purchase",
      displayPrice: "$2.99",
      price: Decimal(string: "2.99") ?? 2.99,
      currencyCode: "USD"
    )
    var entitlementResult: MobileProEntitlementCheckResult = .notEntitled
    var restoreResult: MobileProEntitlementCheckResult = .notEntitled
    var shouldThrowStoreUnavailable = false
    private var continuation: AsyncStream<MobileProTransactionUpdate>.Continuation?

    func setEntitlement(_ value: MobileProEntitlementCheckResult) {
      lock.withLock { entitlementResult = value }
    }

    func setRestore(_ value: MobileProEntitlementCheckResult) {
      lock.withLock { restoreResult = value }
    }

    func setStoreUnavailable(_ value: Bool) {
      lock.withLock { shouldThrowStoreUnavailable = value }
    }

    func emitUpdate(_ update: MobileProTransactionUpdate) {
      lock.withLock { continuation }?.yield(update)
    }

    func loadProduct(productID: String) async throws -> MobileProStoreProduct {
      let unavailable = lock.withLock { shouldThrowStoreUnavailable }
      if unavailable {
        throw MobileProStoreError.storeUnavailable("offline")
      }
      return lock.withLock { product }
    }

    func purchase(
      productID: String,
      displayedProduct: MobileProStoreProduct?
    ) async throws -> MobileProPurchaseOutcome {
      let unavailable = lock.withLock { shouldThrowStoreUnavailable }
      if unavailable {
        throw MobileProStoreError.storeUnavailable("offline")
      }
      return .verified(
        MobileProTransactionRecord(
          productID: productID,
          transactionID: 1001,
          originalTransactionID: 1001,
          purchaseDate: Issue399MobileAskPurePTTests.fixedNow
        )
      )
    }

    func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
      let unavailable = lock.withLock { shouldThrowStoreUnavailable }
      if unavailable {
        throw MobileProStoreError.storeUnavailable("offline")
      }
      return lock.withLock { restoreResult }
    }

    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      let unavailable = lock.withLock { shouldThrowStoreUnavailable }
      if unavailable {
        throw MobileProStoreError.storeUnavailable("offline")
      }
      return lock.withLock { entitlementResult }
    }

    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { cont in
        lock.withLock { continuation = cont }
      }
    }
  }

  private func makeIsolatedEnvironment(
    profiles: [ServerProfile] = [],
    storeClient: ControllableStoreClient = ControllableStoreClient()
  ) throws -> (MobileAppEnvironment, PurePTStore, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue399.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    if !profiles.isEmpty {
      try store.saveProfiles(profiles)
      store.setSelectedProfileID(profiles[0].id)
    }
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      resourceChecker: { MobileCoreResourceStatus.checkLive() },
      proStoreClient: storeClient,
      externalAIConfigStore: AskPurePTExternalProviderConfigStore(userDefaults: defaults),
      externalAICredentialStore: AskPurePTExternalProviderCredentialStore(
        secretStore: InMemoryCredentialStore()
      ),
      usesStubBackendByDefault: true
    )
    return (env, store, defaults, suite)
  }

  @Test("Adaptive layout resolves compact sheet on iPhone and side-by-side on iPad")
  func layoutModeAndRotation() {
    #expect(
      MobileAskPurePTLayoutMode.resolve(isPad: false, horizontalSizeClass: .compact)
        == .compactSheet
    )
    #expect(
      MobileAskPurePTLayoutMode.resolve(isPad: false, horizontalSizeClass: .regular)
        == .compactSheet
    )
    #expect(
      MobileAskPurePTLayoutMode.resolve(isPad: true, horizontalSizeClass: .compact)
        == .compactSheet
    )
    #expect(
      MobileAskPurePTLayoutMode.resolve(isPad: true, horizontalSizeClass: .regular)
        == .sideBySide
    )
  }

  @Test("StoreKit Free, Pro, outage, restore, and revocation gate Ask PurePT properly")
  func entitlementLifecycleAndRevocationInvalidation() async throws {
    let profile = ServerProfile(name: "SYNTH_LAB", host: "198.51.100.10", port: 9091)
    let client = ControllableStoreClient()
    let (env, store, defaults, suite) = try makeIsolatedEnvironment(
      profiles: [profile],
      storeClient: client
    )
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = MobileShellModel(
      environment: env,
      enableAutomaticEntitlementRefresh: false
    )
    // Free tier cannot execute Ask PurePT queries.
    #expect(!model.hasProAccess)
    #expect(!model.askController.hasProAccess)
    await model.askController.ask("Show live transfer status")
    #expect(model.askController.cards.isEmpty)

    // Restore verified launch purchase unlocks Ask PurePT.
    let activeTx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 700,
      originalTransactionID: 700,
      purchaseDate: Self.fixedNow
    )
    client.setRestore(.entitled(activeTx))
    await model.proEntitlement.restorePurchases()
    #expect(model.hasProAccess)
    #expect(model.askController.hasProAccess)

    // Temporary store outage preserves verified Pro access offline.
    client.setStoreUnavailable(true)
    await model.proEntitlement.refreshEntitlements()
    #expect(model.hasProAccess)
    #expect(model.askController.hasProAccess)

    // Generate a card while Pro is unlocked.
    model.askController.isPresented = true
    await model.askController.ask("Show live transfer status")
    #expect(model.askController.cards.count == 1)
    #expect(model.askController.cards[0].isReadOnly)

    // Verified revocation locks Ask PurePT, closes panel, and invalidates existing cards.
    client.setStoreUnavailable(false)
    let revoked = MobileProRevocationRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 700,
      originalTransactionID: 700,
      purchaseDate: Self.fixedNow,
      revocationDate: Self.fixedNow.addingTimeInterval(3600),
      reason: .other
    )
    client.setEntitlement(.revoked(revoked))
    await model.proEntitlement.refreshEntitlements()
    #expect(!model.hasProAccess)
    #expect(!model.askController.hasProAccess)
    #expect(!model.askController.isPresented)
    #expect(model.askController.cards[0].isInvalidated)
    #expect(model.askController.resolveAction(for: model.askController.cards[0]) == nil)

    // Confirm all 4 Free App Intents remain available before purchase and after revocation.
    let intentService = MobileReadOnlyQueryService(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      nowProvider: { Self.fixedNow }
    )
    try await MobileReadOnlyIntentRuntime.$current.withValue(intentService) {
      let status = try await MobileGetTransferStatusIntent().perform()
      let errors = try await MobileCheckErrorsIntent().perform()
      let safety = try await MobileCheckPTSafetyIntent().perform()
      let hnr = try await MobileCheckHitAndRunIntent().perform()
      #expect(status.value != nil)
      #expect(errors.value != nil)
      #expect(safety.value != nil)
      #expect(hnr.value != nil)
    }
  }

  @Test("All five domains, follow-ups, overlap disclaimers, and fallback work offline")
  func fiveDomainsFallbackAndAccessibility() async throws {
    let profile = ServerProfile(name: "NAS Alpha", host: "198.51.100.20", port: 9091)
    let (_, store, defaults, suite) = try makeIsolatedEnvironment(profiles: [profile])
    defer { defaults.removePersistentDomain(forName: suite) }

    let controller = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: true,
      model: UnavailableTestModel(reason: .deviceNotEligible),
      nowProvider: { Self.fixedNow }
    )
    controller.handleScopeChange(
      serverID: profile.id,
      isCombined: false,
      serverName: profile.name,
      authorizedServerIDs: [profile.id]
    )

    #expect(controller.isModelUnavailableFallback)
    #expect(controller.fallbackNotice != nil)

    for mode in [AppLanguageMode.english, AppLanguageMode.simplifiedChinese] {
      await L10n.withLanguageMode(mode) {
        let suggestions = controller.suggestedQuestions()
        let kinds = Set(suggestions.map(\.kind))
        #expect(kinds.contains(.transferStatus))
        #expect(kinds.contains(.trackerErrors))
        #expect(kinds.contains(.hitAndRun))
        #expect(kinds.contains(.advancedFilter))
        #expect(kinds.contains(.reclaimCandidates))

        // Reclaim candidates card explains unknown physical storage overlap locally.
        if let reclaim = suggestions.first(where: { $0.kind == .reclaimCandidates }) {
          await controller.submitSuggestion(reclaim)
          if let card = controller.cards.first {
            #expect(card.kind == .reclaimCandidates)
            #expect(card.isReadOnly)
            #expect(!card.serverScopeLabel.isEmpty)
            #expect(!card.unitsLabel.isEmpty)
            #expect(!card.formattedObservedAt.isEmpty)
            #expect(!card.voiceOverSummary.isEmpty)
            let note = card.limitationNote ?? ""
            #expect(note.contains("overlap") || note.contains("重叠"))
            #expect(note.contains("hardlink") || note.contains("硬链接"))
          }
        }
      }
    }

    // Exercise all four non-reclaim domains plus follow-ups in structured fallback mode.
    await L10n.withLanguageMode(.english) {
      let suggestions = controller.suggestedQuestions()
      for kind in [
        MobileAskPurePTCardKind.transferStatus,
        MobileAskPurePTCardKind.trackerErrors,
        MobileAskPurePTCardKind.hitAndRun,
        MobileAskPurePTCardKind.advancedFilter,
      ] {
        guard let starter = suggestions.first(where: { $0.kind == kind }) else {
          Issue.record("Missing starter suggestion for \(kind)")
          continue
        }
        await controller.submitSuggestion(starter)
        let card = controller.cards.first
        #expect(card?.kind == kind)
        #expect(card?.isReadOnly == true)

        if let followUp = card?.followUpSuggestions.first {
          await controller.submitSuggestion(followUp)
          #expect(controller.cards.first?.kind != .clarification)
        }
      }
    }

    // Combined scope rejects single-server reclaim queries instead of running multi-server.
    controller.handleScopeChange(
      serverID: nil,
      isCombined: true,
      serverName: nil,
      authorizedServerIDs: [profile.id]
    )
    await controller.ask("Show single-server reclaim candidates")
    #expect(controller.cards.first?.kind == .unsupported)

    // Read-only refusal on mutation questions.
    await controller.ask("delete all stalled torrents")
    #expect(controller.cards.first?.kind == .unsupported)
    #expect(controller.cards.first?.isReadOnly == true)

    // Scope change invalidates prior results and blocks stale actions.
    let otherID = UUID()
    controller.handleScopeChange(
      serverID: otherID,
      isCombined: false,
      serverName: "NAS Beta",
      authorizedServerIDs: [profile.id, otherID]
    )
    #expect(controller.invalidationNotice != nil)
    #expect(controller.cards.allSatisfy { $0.isInvalidated })
    if let first = controller.cards.first {
      #expect(controller.resolveAction(for: first) == nil)
    }

    // Verify Dynamic Type accessibility view instantiation does not fail.
    let view = MobileAskPurePTView(
      controller: controller,
      layoutMode: .compactSheet,
      onPerformAction: { _ in },
      onRequestUpgrade: {},
      onClose: {}
    )
    .environment(\.dynamicTypeSize, .accessibility4)
    _ = view
  }

  private final class DynamicMockModel: AskPurePTLocalModelProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentAvailability: AskPurePTLocalModelAvailability

    init(initialAvailability: AskPurePTLocalModelAvailability) {
      self.currentAvailability = initialAvailability
    }

    var modelName: String { "dynamic-mock" }
    var availability: AskPurePTLocalModelAvailability {
      lock.withLock { currentAvailability }
    }

    func setAvailability(_ value: AskPurePTLocalModelAvailability) {
      lock.withLock { currentAvailability = value }
    }

    func planToolCall(
      question: String,
      previousContext: AskPurePTFollowUpContext?,
      scope: AskPurePTConversationScope,
      locale: String
    ) async throws -> AskPurePTLocalToolPlan {
      .execute(
        AskPurePTQueryRequest(
          operation: AskPurePTQueryType.liveStatus.rawValue,
          scope: scope.serverScope,
          limit: AskPurePTQueryLimits.defaultLimit
        )
      )
    }

    func explain(input: AskPurePTModelInput, locale: String) async throws -> String {
      "Synthetic on-device explanation"
    }
  }

  @Test("Dynamic model availability, saveServer sync, H&R invalidation, and action routing")
  func dynamicModelPolicyInvalidationAndActionRouting() async throws {
    let profile = ServerProfile(name: "Primary", host: "198.51.100.30", port: 9091)
    let client = ControllableStoreClient()
    let (env, store, defaults, suite) = try makeIsolatedEnvironment(
      profiles: [],
      storeClient: client
    )
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = MobileShellModel(
      environment: env,
      enableAutomaticEntitlementRefresh: false
    )
    let activeTx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 800,
      originalTransactionID: 800,
      purchaseDate: Self.fixedNow
    )
    client.setRestore(.entitled(activeTx))
    await model.proEntitlement.restorePurchases()

    // Adding the first server via saveServer updates askController scope immediately.
    let draft = ServerEndpointDraft(
      name: profile.name,
      engine: profile.engine,
      host: profile.host,
      portText: String(profile.port),
      basePath: profile.rpcPath,
      useHTTPS: false,
      username: "",
      password: ""
    )
    let saveOutcome = await model.saveServer(draft: draft, mode: .add, verifyConnection: false)
    guard case .success = saveOutcome else {
      Issue.record("Expected saveServer to succeed")
      return
    }
    #expect(model.askController.activeScopeServerID != nil)
    #expect(model.askController.activeScopeLabel != "No Server")

    await model.askController.ask("Show live transfer status")
    #expect(model.askController.cards.count == 1)

    // Updating H&R policy invalidates prior Ask PurePT cards.
    var updatedPolicy = model.hitAndRunPolicy
    updatedPolicy.isEnabled.toggle()
    #expect(model.updateHitAndRunPolicy(updatedPolicy))
    #expect(model.askController.cards.allSatisfy { $0.isInvalidated })

    // Verify action routing resets stale search/filter and fails closed on unloaded task.
    let nav = MobileShellNavigationState()
    let owner = MobileShellModel.InspectorOwner()
    model.transferBrowser.setSearchQuery("stale")
    #expect(
      model.applyAskPurePTAction(
        .openFilteredList(filter: .errors, searchText: nil),
        navigation: nav,
        owner: owner
      )
    )
    #expect(model.transferBrowser.searchQuery.isEmpty)

    model.transferBrowser.setFilter(.paused)
    #expect(
      model.applyAskPurePTAction(
        .applyStandardSearch(query: "ubuntu"),
        navigation: nav,
        owner: owner
      )
    )
    #expect(model.transferBrowser.searchQuery == "ubuntu")

    let missingID = TorrentID(String(repeating: "f", count: 40))
    if let activeID = model.activeServerID {
      let opened = model.applyAskPurePTAction(
        .openTask(ScopedTorrentID(serverID: activeID, torrentID: missingID)),
        navigation: nav,
        owner: owner
      )
      #expect(!opened)
      #expect(model.lastActionError != nil)
    }

    // Combined-view H&R filter action routes to Safety instead of emptying combined list.
    #expect(model.switchToCombinedView())
    #expect(
      model.applyAskPurePTAction(
        .openFilteredList(filter: .hitAndRun, searchText: nil),
        navigation: nav,
        owner: owner
      )
    )
    #expect(nav.activeSection == .safety)

    // Dynamic model availability transitions from unavailable to available without restart.
    let dynamicModel = DynamicMockModel(initialAvailability: .unavailable(.modelNotReady))
    let dynamicController = MobileAskPurePTController(
      store: store,
      backendFactory: { StubTorrentBackend(profile: $0) },
      hasProAccess: true,
      model: dynamicModel,
      nowProvider: { Self.fixedNow }
    )
    if let saved = model.savedServer {
      dynamicController.handleScopeChange(
        serverID: saved.id,
        isCombined: false,
        serverName: saved.redactedName,
        authorizedServerIDs: [saved.id]
      )
    }
    #expect(dynamicController.isModelUnavailableFallback)
    dynamicModel.setAvailability(.available)
    dynamicController.refreshModelAvailability()
    #expect(!dynamicController.isModelUnavailableFallback)
    await dynamicController.ask("Show live transfer status")
    #expect(dynamicController.cards.first?.explanation == "Synthetic on-device explanation")
  }
}
