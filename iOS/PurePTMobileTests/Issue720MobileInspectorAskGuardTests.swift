import Foundation
import PurePTCore
import PurePTFoundationModels
import Testing

@testable import PurePTMobile

/// Tests that side-by-side Ask PurePT does not interrupt a pending inspector command (#720).
@Suite("Issue #720 Mobile Inspector Ask Guard")
@MainActor
struct Issue720MobileInspectorAskGuardTests {
  private nonisolated static let fixedNow = Date(timeIntervalSince1970: 1_750_002_000)

  private final class EntitledStoreClient: MobileProStoreClient, @unchecked Sendable {
    private let record = MobileProTransactionRecord(
      productID: MobileProProductCatalog.productID,
      transactionID: 720,
      originalTransactionID: 720,
      purchaseDate: Issue720MobileInspectorAskGuardTests.fixedNow
    )

    func loadProduct(productID: String) async throws -> MobileProStoreProduct {
      MobileProStoreProduct(
        id: productID,
        displayName: "PurePT Mobile Pro",
        description: "One-time purchase",
        displayPrice: "$2.99",
        price: Decimal(string: "2.99") ?? 2.99,
        currencyCode: "USD"
      )
    }

    func purchase(
      productID: String,
      displayedProduct: MobileProStoreProduct?
    ) async throws -> MobileProPurchaseOutcome {
      .verified(record)
    }

    func restorePurchases(productID: String) async throws -> MobileProEntitlementCheckResult {
      .entitled(record)
    }

    func currentEntitlementStatus(
      productID: String
    ) async throws -> MobileProEntitlementCheckResult {
      .entitled(record)
    }

    func transactionUpdates(productID: String) -> AsyncStream<MobileProTransactionUpdate> {
      AsyncStream { _ in }
    }
  }

  private actor AsyncSignal {
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
      guard !isSignaled else { return }
      isSignaled = true
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    func wait() async {
      guard !isSignaled else { return }
      await withCheckedContinuation { continuation in
        if isSignaled {
          continuation.resume()
        } else {
          waiters.append(continuation)
        }
      }
    }
  }

  private actor GatedPreflightBackend: TorrentBackend {
    nonisolated let engineKind: EngineKind
    var currentProfile: ServerProfile
    var currentProfileEpoch: UInt64 = 1
    private(set) var sessionSyncState = BackendSessionSyncState(
      sessionID: "issue-720-session",
      rotationCount: 0
    )
    private let torrent: Torrent
    private var gateEnabled = false
    private var gateEntered: AsyncSignal?
    private var gateRelease: AsyncSignal?
    private var reannounceCount = 0

    init(profile: ServerProfile, torrent: Torrent) {
      self.engineKind = profile.engine
      self.currentProfile = profile
      self.torrent = torrent
    }

    func updateProfile(_ newProfile: ServerProfile) {
      currentProfile = newProfile
      currentProfileEpoch &+= 1
    }

    func clearSession() {}

    func armPreflightGate(entered: AsyncSignal, release: AsyncSignal) {
      gateEnabled = true
      gateEntered = entered
      gateRelease = release
    }

    func currentReannounceCount() -> Int {
      reannounceCount
    }

    func getSession() async throws -> SessionConfig {
      SessionConfig(
        version: "4.0.6",
        rpcVersion: 17,
        downloadDir: "/downloads",
        dhtEnabled: false,
        pexEnabled: false,
        lpdEnabled: false
      )
    }

    func getSession(timeout: TimeInterval) async throws -> SessionConfig {
      try await getSession()
    }

    func setSession(_ updates: SessionUpdate) async throws {}
    func enforcePTSafeMode() async throws {}
    func getSessionStats() async throws -> SessionStats { SessionStats() }
    func getSessionStats(timeout: TimeInterval) async throws -> SessionStats { SessionStats() }
    func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
      FleetPollTelemetry(stats: SessionStats(), summaries: [])
    }
    func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary] {
      []
    }
    func portTest() async throws -> Bool { true }
    func getFreeSpace(path: String) async throws -> FreeSpaceResult {
      FreeSpaceResult(path: path, sizeBytes: 100_000_000_000)
    }

    func getTorrents(
      ids: [TorrentID]?,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> [Torrent] {
      if gateEnabled, ids != nil {
        gateEnabled = false
        let entered = gateEntered
        let release = gateRelease
        gateEntered = nil
        gateRelease = nil
        await entered?.signal()
        await release?.wait()
      }
      if let ids {
        return ids.contains(torrent.id) ? [torrent] : []
      }
      return [torrent]
    }

    func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(torrents: [torrent], removedIDs: [])
    }

    func getTorrentDelta(
      target: TorrentQueryTarget,
      includeFiles: Bool,
      includeFileStats: Bool?,
      includePeers: Bool,
      includePieces: Bool
    ) async throws -> TorrentDeltaResponse {
      TorrentDeltaResponse(torrents: [torrent], removedIDs: [])
    }

    func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
      [:]
    }

    func addTorrent(
      metainfoBase64: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      filesUnwanted: [Int],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      AddTorrentResult(
        id: torrent.id,
        transmissionID: 1,
        name: torrent.name,
        hashString: torrent.hashString,
        isDuplicate: false
      )
    }

    func addTorrent(
      filenameOrMagnet: String,
      downloadDir: String?,
      paused: Bool,
      labels: [String],
      canSubmit: TorrentAddCheck?
    ) async throws -> AddTorrentResult {
      try await addTorrent(
        metainfoBase64: "",
        downloadDir: downloadDir,
        paused: paused,
        labels: labels,
        filesUnwanted: [],
        canSubmit: canSubmit
      )
    }

    func startTorrents(ids: [TorrentID]?) async throws {}
    func stopTorrents(ids: [TorrentID]?) async throws {}
    func verifyTorrents(ids: [TorrentID]) async throws {}

    func reannounceTorrents(ids: [TorrentID]) async throws {
      reannounceCount += 1
    }

    func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {}
    func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {}
    func setFilesPriority(
      torrentID: TorrentID,
      fileIndices: [Int],
      priority: TorrentFilePriority
    ) async throws {}
    func setTorrentSeedingLimits(
      ids: [TorrentID],
      update: TorrentSeedingLimitsUpdate
    ) async throws {}
    func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {}
    func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {}
    func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {}
    func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {}
    func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {}
    func updateTorrentTrackers(
      ids: [TorrentID],
      trackerList: String?,
      fallbackUpdate: TorrentTrackerUpdate,
      preferTrackerList: Bool
    ) async throws {}
  }

  private func makeFixture() throws -> (
    MobileShellModel,
    ServerProfile,
    Torrent,
    GatedPreflightBackend,
    UserDefaults,
    String
  ) {
    let suite = "com.purept.ios.tests.issue720.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let store = PurePTStore(userDefaults: defaults, credentialStore: InMemoryCredentialStore())
    let profile = ServerProfile(name: "SYNTH_IPAD", host: "198.51.100.72", port: 9091)
    try store.saveProfiles([profile])
    store.setSelectedProfileID(profile.id)

    let hash = "7200000000000000000000000000000000000001"
    let torrent = Torrent(
      id: TorrentID(hash),
      name: "Ubuntu-24.04-Server.iso",
      status: .seed,
      percentDone: 1.0,
      totalSize: 2_000_000_000,
      leftUntilDone: 0,
      rateDownload: 0,
      rateUpload: 50_000,
      uploadRatio: 1.5,
      uploadedEver: 3_000_000_000,
      downloadedEver: 2_000_000_000,
      eta: -1,
      error: 0,
      errorString: "",
      downloadDir: "/downloads",
      addedDate: 1_750_000_000,
      trackerStats: [
        TrackerStat(
          id: 1,
          announce: "https://tracker.example.com/announce",
          tier: 0
        )
      ],
      labels: [],
      hashString: hash,
      isPrivate: true,
      secondsSeeding: 3600
    )
    let backend = GatedPreflightBackend(profile: profile, torrent: torrent)
    let env = MobileAppEnvironment(
      store: store,
      backendFactory: { _ in backend },
      resourceChecker: { MobileCoreResourceStatus.checkLive() },
      proStoreClient: EntitledStoreClient(),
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
    return (model, profile, torrent, backend, defaults, suite)
  }

  @Test("Side-by-side Ask stays blocked during pending reannounce and opens after completion")
  func sideBySideAskWaitsForPendingInspectorCommand() async throws {
    let (model, profile, torrent, backend, defaults, suite) = try makeFixture()
    defer { defaults.removePersistentDomain(forName: suite) }

    await model.proEntitlement.refreshEntitlements()
    #expect(model.hasProAccess)

    await model.transferBrowser.refreshNow(forceFullSync: true)
    let navigation = MobileShellNavigationState()
    let owner = MobileShellModel.InspectorOwner()

    let opened = model.inspectTask(
      serverID: profile.id,
      torrentID: torrent.id,
      owner: owner
    )
    #expect(opened)
    let scopedID = ScopedTorrentID(serverID: profile.id, torrentID: torrent.id)
    navigation.selectTask(scopedID)

    // Gate the reannounce detail preflight so the inspector owns a pending command.
    let entered = AsyncSignal()
    let release = AsyncSignal()
    await backend.armPreflightGate(entered: entered, release: release)

    let reannounceTask = Task { @MainActor in
      await model.taskController.reannounce(
        expectedTorrentID: torrent.id,
        expectedServerID: profile.id
      )
    }
    await entered.wait()

    #expect(model.taskController.pendingAction == .reannounce)
    #expect(model.taskController.isCommandPending)
    #expect(
      model.isSideBySideAskBlocked(layoutMode: .sideBySide, owner: owner)
    )
    #expect(
      !model.isSideBySideAskBlocked(layoutMode: .compactSheet, owner: owner)
    )

    // Attempting to launch side-by-side Ask must not close the inspector or clear pending state.
    let blockedOpen = model.openAskPurePT(
      askLayoutMode: .sideBySide,
      navigation: navigation,
      owner: owner
    )
    #expect(!blockedOpen)
    #expect(!model.askController.isPresented)
    #expect(model.inspectorOwner === owner)
    #expect(model.inspectedTask == scopedID)
    #expect(navigation.inspectedTask == scopedID)
    #expect(model.taskController.pendingAction == .reannounce)
    #expect(model.taskController.isCommandPending)

    // Release the preflight gate and verify reannounce runs to completion.
    await release.signal()
    await reannounceTask.value

    #expect(!model.taskController.isCommandPending)
    #expect(model.taskController.pendingAction == nil)
    #expect(await backend.currentReannounceCount() == 1)
    #expect(model.taskController.feedback?.isError == false)

    // Once the command finishes, side-by-side Ask opens normally and closes the inspector.
    #expect(
      !model.isSideBySideAskBlocked(layoutMode: .sideBySide, owner: owner)
    )
    let reopened = model.openAskPurePT(
      askLayoutMode: .sideBySide,
      navigation: navigation,
      owner: owner
    )
    #expect(reopened)
    #expect(model.askController.isPresented)
    #expect(model.inspectedTask == nil)
    #expect(navigation.inspectedTask == nil)
    #expect(navigation.activeSection == .transfers)
  }

  @Test("Compact sheet Ask and Free upgrade entry remain allowed while inspector is pending")
  func compactAskAndFreeUpgradeNotBlocked() async throws {
    let (model, profile, torrent, backend, defaults, suite) = try makeFixture()
    defer { defaults.removePersistentDomain(forName: suite) }

    await model.transferBrowser.refreshNow(forceFullSync: true)
    let navigation = MobileShellNavigationState()
    let owner = MobileShellModel.InspectorOwner()

    let opened = model.inspectTask(
      serverID: profile.id,
      torrentID: torrent.id,
      owner: owner
    )
    #expect(opened)
    let scopedID = ScopedTorrentID(serverID: profile.id, torrentID: torrent.id)
    navigation.selectTask(scopedID)

    let entered = AsyncSignal()
    let release = AsyncSignal()
    await backend.armPreflightGate(entered: entered, release: release)

    let reannounceTask = Task { @MainActor in
      await model.taskController.reannounce(
        expectedTorrentID: torrent.id,
        expectedServerID: profile.id
      )
    }
    await entered.wait()

    // Free user: Ask button opens Pro upgrade without dismissing the inspector.
    #expect(!model.hasProAccess)
    #expect(!model.isSideBySideAskBlocked(layoutMode: .sideBySide, owner: owner))
    let freeOpen = model.openAskPurePT(
      askLayoutMode: .sideBySide,
      navigation: navigation,
      owner: owner
    )
    #expect(!freeOpen)
    #expect(navigation.isPaywallPresented)
    #expect(model.inspectedTask == scopedID)
    #expect(model.taskController.pendingAction == .reannounce)

    // Pro user in compact sheet mode: Ask opens as a sheet while preserving the inspector.
    await model.proEntitlement.refreshEntitlements()
    #expect(model.hasProAccess)
    let compactOpen = model.openAskPurePT(
      askLayoutMode: .compactSheet,
      navigation: navigation,
      owner: owner
    )
    #expect(compactOpen)
    #expect(model.askController.isPresented)
    #expect(model.inspectedTask == scopedID)
    #expect(model.taskController.pendingAction == .reannounce)

    await release.signal()
    await reannounceTask.value
    #expect(await backend.currentReannounceCount() == 1)
  }
}
