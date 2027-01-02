import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@testable import PurePTMobile

/// Regression tests ensuring All Servers Ask actions clear prior server chips (#710).
@Suite("Issue #710 Ask All Servers Scope")
@MainActor
struct Issue710AskAllServersScopeTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_003_000)

  private struct UnavailableTestModel: AskPurePTLocalModelProtocol {
    var modelName: String { "unavailable-test" }
    var availability: AskPurePTLocalModelAvailability { .unavailable(.modelNotReady) }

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

  private final class TestProStoreClient: MobileProStoreClient, @unchecked Sendable {
    let product = MobileProStoreProduct(
      id: MobileProProductCatalog.productID,
      displayName: "PurePT Mobile Pro",
      description: "One-time purchase",
      displayPrice: "$2.99",
      price: Decimal(string: "2.99") ?? 2.99,
      currencyCode: "USD"
    )
    let entitlement: MobileProEntitlementCheckResult

    init(entitlement: MobileProEntitlementCheckResult) {
      self.entitlement = entitlement
    }

    func loadProduct(productID: String) async throws -> MobileProStoreProduct { product }

    func purchase(
      productID: String,
      displayedProduct: MobileProStoreProduct?
    ) async throws -> MobileProPurchaseOutcome {
      .userCancelled
    }

    func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
      entitlement
    }

    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      entitlement
    }

    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { _ in }
    }
  }

  private static func makeTorrent(
    hashChar: String,
    name: String,
    status: TorrentStatus
  ) -> Torrent {
    Torrent(
      id: TorrentID(String(repeating: hashChar, count: 40)),
      name: name,
      status: status,
      percentDone: status == .stopped ? 0.5 : 1.0,
      totalSize: 1_048_576,
      leftUntilDone: status == .stopped ? 524_288 : 0,
      rateDownload: 0,
      rateUpload: status == .seed ? 128_000 : 0,
      uploadRatio: 1.0,
      uploadedEver: 1_048_576,
      downloadedEver: 1_048_576,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_735_000_000,
      isPrivate: true
    )
  }

  private static func waitForProjection(
    _ coordinator: MobileFleetTransferCoordinator,
    timeoutSeconds: TimeInterval = 5,
    matching predicate: () -> Bool
  ) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if predicate() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return predicate()
  }

  private func makeModel(
    serverA: ServerProfile,
    serverB: ServerProfile
  ) throws -> (MobileShellModel, MobileAskPurePTController, UserDefaults, String) {
    let suite = "com.purept.ios.tests.issue710.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    try store.saveProfiles([serverA, serverB])
    store.setSelectedProfileID(serverA.id)

    let torrentsA = [
      Self.makeTorrent(hashChar: "a", name: "alpha-seed.iso", status: .seed)
    ]
    let torrentsB = [
      Self.makeTorrent(hashChar: "b", name: "beta-paused-one.iso", status: .stopped),
      Self.makeTorrent(hashChar: "c", name: "beta-paused-two.iso", status: .stopped),
    ]
    let statsA = SessionStats(
      activeTorrentCount: 1,
      downloadSpeed: 0,
      pausedTorrentCount: 0,
      torrentCount: torrentsA.count,
      uploadSpeed: 128_000
    )
    let statsB = SessionStats(
      activeTorrentCount: 0,
      downloadSpeed: 0,
      pausedTorrentCount: 2,
      torrentCount: torrentsB.count,
      uploadSpeed: 0
    )
    let safeConfig = SessionConfig(
      version: "Transmission 4.0.6",
      rpcVersion: 17,
      downloadDir: "/downloads",
      dhtEnabled: false,
      pexEnabled: false,
      lpdEnabled: false
    )

    let serverAID = serverA.id
    let proTx = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 710,
      originalTransactionID: 710,
      purchaseDate: Self.fixedNow
    )
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { profile in
        if profile.id == serverAID {
          return StubTorrentBackend(
            profile: profile,
            sessionConfig: safeConfig,
            sessionStats: statsA,
            torrents: torrentsA
          )
        }
        return StubTorrentBackend(
          profile: profile,
          sessionConfig: safeConfig,
          sessionStats: statsB,
          torrents: torrentsB
        )
      },
      resourceChecker: { MobileCoreResourceStatus.checkLive() },
      proStoreClient: TestProStoreClient(entitlement: .entitled(proTx)),
      externalAIConfigStore: AskPurePTExternalProviderConfigStore(userDefaults: defaults),
      externalAICredentialStore: AskPurePTExternalProviderCredentialStore(
        secretStore: InMemoryCredentialStore()
      ),
      usesStubBackendByDefault: true
    )

    let model = MobileShellModel(
      environment: env,
      enableAutomaticEntitlementRefresh: false
    )
    let askController = MobileAskPurePTController(
      store: store,
      backendFactory: env.backendFactory,
      hasProAccess: true,
      model: UnavailableTestModel(),
      nowProvider: { Self.fixedNow }
    )
    return (model, askController, defaults, suite)
  }

  @Test("Open Filtered List and Use Standard Search clear prior server chip in All Servers")
  func askActionsClearServerFilterChipInCombinedView() async throws {
    let serverA = ServerProfile(name: "Server A", host: "198.51.100.10", port: 9091)
    let serverB = ServerProfile(name: "Server B", host: "198.51.100.20", port: 9091)
    let (model, askController, defaults, suite) = try makeModel(
      serverA: serverA,
      serverB: serverB
    )
    defer {
      model.fleetCoordinator.deactivate()
      defaults.removePersistentDomain(forName: suite)
    }

    await model.proEntitlement.restorePurchases()
    #expect(model.switchToCombinedView())
    await model.fleetCoordinator.refreshAll(forceSessionFetch: true)

    let loadedBoth = await Self.waitForProjection(model.fleetCoordinator) {
      model.fleetCoordinator.visibleRows.count == 3
    }
    #expect(loadedBoth)

    // Pre-select Server A chip so only alpha-seed.iso is visible.
    model.fleetCoordinator.setServerFilter(serverA.id)
    let filteredToA = await Self.waitForProjection(model.fleetCoordinator) {
      model.fleetCoordinator.visibleRows.map(\.name) == ["alpha-seed.iso"]
    }
    #expect(filteredToA)
    #expect(model.fleetCoordinator.serverFilterID == serverA.id)

    // Ask in All Servers scope for paused tasks (only on Server B).
    askController.handleScopeChange(
      serverID: nil,
      isCombined: true,
      serverName: nil,
      authorizedServerIDs: [serverA.id, serverB.id]
    )
    #expect(model.askController.activeScopeServerID == nil)
    #expect(model.askController.activeScopeLabel == L10n.string("All Servers"))

    await askController.ask("Show paused tasks")
    let card = try #require(askController.cards.first)
    #expect(card.serverScopeLabel == L10n.string("All Servers"))
    #expect(card.facts.first { $0.key == "matched_count" }?.value == "2")

    let action = try #require(askController.resolveAction(for: card))
    #expect(action == .openFilteredList(filter: .paused, searchText: nil))

    let nav = MobileShellNavigationState()
    nav.selectSection(.settings)
    let owner = MobileShellModel.InspectorOwner()

    #expect(model.applyAskPurePTAction(action, navigation: nav, owner: owner))
    #expect(nav.activeSection == .transfers)
    #expect(model.fleetCoordinator.serverFilterID == nil)
    #expect(model.fleetCoordinator.activeFilter == .paused)
    #expect(model.fleetCoordinator.searchQuery.isEmpty)

    let showsServerBPaused = await Self.waitForProjection(model.fleetCoordinator) {
      Set(model.fleetCoordinator.visibleRows.map(\.name))
        == Set(["beta-paused-one.iso", "beta-paused-two.iso"])
    }
    #expect(showsServerBPaused)
    #expect(model.fleetCoordinator.visibleRows.allSatisfy { $0.serverID == serverB.id })

    // Re-select Server A chip and verify Use Standard Search also restores All Servers.
    model.fleetCoordinator.setServerFilter(serverA.id)
    let refilteredToA = await Self.waitForProjection(model.fleetCoordinator) {
      model.fleetCoordinator.serverFilterID == serverA.id
        && model.fleetCoordinator.visibleRows.isEmpty
    }
    #expect(refilteredToA)

    #expect(
      model.applyAskPurePTAction(
        .applyStandardSearch(query: "beta-paused-one"),
        navigation: nav,
        owner: owner
      )
    )
    #expect(model.fleetCoordinator.serverFilterID == nil)
    #expect(model.fleetCoordinator.activeFilter == .all)
    #expect(model.fleetCoordinator.searchQuery == "beta-paused-one")

    let showsStandardSearchHit = await Self.waitForProjection(model.fleetCoordinator) {
      model.fleetCoordinator.visibleRows.map(\.name) == ["beta-paused-one.iso"]
    }
    #expect(showsStandardSearchHit)
    #expect(model.fleetCoordinator.visibleRows.first?.serverID == serverB.id)
  }
}
