import Foundation
import PurePTCore
import Testing

@testable import PurePTMobile

@Suite("Issue #351 iOS Presets, Rules & Batch Actions")
struct Issue351MobilePresetsAndBatchTests {
  private static func makeProStoreClient() -> StubMobileProStoreClient {
    let record = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 351,
      originalTransactionID: 351,
      purchaseDate: Date(timeIntervalSince1970: 1_750_000_000)
    )
    return StubMobileProStoreClient(
      purchaseOutcome: .verified(record),
      entitlementResult: .entitled(record),
      restoreResult: .entitled(record)
    )
  }

  private static func makeIsolatedStore() throws -> (PurePTStore, String, UserDefaults) {
    let suite = "com.purept.ios.tests.issue351.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    return (store, suite, defaults)
  }

  @Test("Rule preset labels mask pooled server secrets without changing the saved directory")
  @MainActor
  func testRulePresetDisplay() {
    let path = "/downloads/bluebird/redfox"
    let servers = ["bluebird", "redfox"].map { password in
      let profile = ServerProfile(
        id: UUID(), name: "NAS", host: "192.168.1.20", port: 9091,
        rpcPath: "/transmission/rpc", password: password, downloadDirPresets: [path],
        engine: .transmission)
      return SavedServerState(profile: profile, hasStoredPassword: true)
    }
    let display = DirectoryPresetDraft.display(path, servers: servers)
    #expect(!display.contains("bluebird"))
    #expect(!display.contains("redfox"))
    var selected = DirectoryPresetDraft(path: path, servers: servers)
    #expect(selected.text.isEmpty)
    #expect(selected.maskedPlaceholder == display)
    #expect(selected.path == path)
    selected.text = "/manual"
    #expect(selected.path == "/manual")
    #expect(selected.maskedPlaceholder == nil)
    var plain = DirectoryPresetDraft(path: "/movies", servers: servers)
    #expect(plain.text == "/movies")
    plain.text = ""
    #expect(plain.path.isEmpty)
  }

  @Test("MobileProProductCatalog ships directoryPresetsAndBatchActions")
  func testShippedCatalogIncludesIssue351Feature() {
    #expect(MobileProFeature.directoryPresetsAndBatchActions.isShippedInCurrentRelease)
    #expect(
      MobileProProductCatalog.shippedBenefits.contains(.directoryPresetsAndBatchActions)
    )
  }

  @Test("Free users are gated from preset/rule CRUD and batch actions while retaining manual entry")
  @MainActor
  func testFreeGatingAndRevocationRetention() async throws {
    let (store, suite, defaults) = try Self.makeIsolatedStore()
    defer { defaults.removePersistentDomain(forName: suite) }

    let profile = ServerProfile(
      id: UUID(),
      name: "Home NAS",
      host: "192.168.1.20",
      port: 9091,
      rpcPath: "/transmission/rpc",
      engine: .transmission
    )
    try store.upsertProfile(profile, credentialUpdate: .set)

    let model = MobileShellModel(
      environment: .stub(store: store, proStoreClient: Self.makeProStoreClient())
    )
    #expect(!model.hasProAccess)
    #expect(throws: MobileDirectoryPresetError.proRequired) {
      try model.addDirectoryPreset("/downloads/movies", to: profile.id)
    }
    #expect(!model.requestBatchAction(.pause, targets: []))

    // Manual entry remains available for Free users.
    let freePicker = MobileDirectoryPresetPickerModel(
      serverProfile: profile,
      sessionDownloadDir: "/downloads",
      hasProAccess: false
    )
    #expect(freePicker.allowsManualEntry)
    #expect(
      freePicker.resolveStatus(for: "/downloads/custom") == .manualEntry(path: "/downloads/custom"))

    // Unlock Pro and configure presets + rules.
    await model.proEntitlement.purchase()
    #expect(model.hasProAccess)

    try model.addDirectoryPreset("/downloads/movies", to: profile.id)
    try model.editDirectoryPreset(
      oldPath: "/downloads/movies",
      to: "/downloads/films",
      for: profile.id
    )
    #expect(model.savedServers.first?.profile.downloadDirPresets == ["/downloads/films"])

    let rule = MobileAutoCategoryRule(
      name: "Films",
      trackerHost: "films.example.org",
      category: "Films",
      labels: ["hd"],
      directoryPreset: "/downloads/films"
    )
    try model.upsertAutoCategoryRule(rule)
    #expect(model.autoCategoryRules.count == 1)

    // Delete preset cleanly.
    try model.deleteDirectoryPreset("/downloads/films", from: profile.id)
    #expect(model.savedServers.first?.profile.downloadDirPresets.isEmpty == true)

    // Saved rules persist on disk across reloads.
    let reloaded = MobileShellModel(
      environment: .stub(store: store, proStoreClient: Self.makeProStoreClient())
    )
    #expect(reloaded.autoCategoryRules.count == 1)

    // Priority sorting on upsert and atomic multi-delete by UUID.
    let low = MobileAutoCategoryRule(
      name: "Low",
      priority: 200,
      trackerHost: "low.example.org",
      labels: ["low"]
    )
    let high = MobileAutoCategoryRule(
      name: "High",
      priority: 10,
      trackerHost: "high.example.org",
      labels: ["high"]
    )
    try model.upsertAutoCategoryRule(low)
    try model.upsertAutoCategoryRule(high)
    #expect(model.autoCategoryRules.first?.id == high.id)
    #expect(model.autoCategoryRules.last?.id == low.id)

    try model.deleteAutoCategoryRules(ids: [rule.id, low.id])
    #expect(model.autoCategoryRules.map(\.id) == [high.id])

    // Editing directory presets keeps an open import destination valid.
    let importCoordinator = model.makeImportCoordinator(for: profile)
    try model.addDirectoryPreset("/downloads/anime", to: profile.id)
    #expect(importCoordinator.isDestinationCurrent(profile))
  }

  @Test("Localization keys for Issue #351 resolve in English, Spanish, and Simplified Chinese")
  func testIssue351LocalizationKeys() {
    let keys = [
      "Directory Presets",
      "Auto Category & Label Rules",
      "Saved Presets",
      "Category & Labels",
      "Remove Tasks Only (Keep Files)",
      "Remove Tasks & Delete Data",
      "Retry Failed Items (%lld)",
      "Multiple rules matched. Using \"%@\" over: %@.",
    ]
    for mode in [AppLanguageMode.spanish, .simplifiedChinese] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          #expect(L10n.string(key) != key, "Missing translation for '\(key)' in \(mode)")
        }
      }
    }
  }
}
