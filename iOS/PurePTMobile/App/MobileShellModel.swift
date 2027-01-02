import Foundation
import Observation
import PurePTCore
import PurePTFoundationModels

extension ServerProfile {
  var redactedDisplayName: String {
    MobileTorrentImporter.displayText(name, secrets: [password])
  }

  /// Compares connection and destination identity while ignoring saved directory preset edits.
  func matchesImportDestination(of other: ServerProfile) -> Bool {
    id == other.id
      && name == other.name
      && remotePathMappings == other.remotePathMappings
      && fleetMonitoringEnabled == other.fleetMonitoringEnabled
      && matchesEndpointConfiguration(of: other)
      && activeEndpointID == other.activeEndpointID
  }
}

/// Summary returned by a backend connectivity verification probe.
struct BackendProbeSummary: Equatable, Sendable {
  let serverName: String
  let engineName: String
  let daemonVersion: String
  let isPTSafe: Bool
  let activeTorrentCount: Int
  let usedStubBackend: Bool
}

/// Lifecycle state for the foundation shell's backend verification probe.
enum BackendProbeState: Equatable, Sendable {
  case idle
  case probing
  case succeeded(BackendProbeSummary)
  case failed(String)
}

/// Lifecycle state for testing connectivity against a configured server profile.
enum MobileServerTestState: Equatable, Sendable {
  case idle
  case testing
  case succeeded(ServerConnectionTestSummary)
  case failed(ServerConnectionDiagnosis)
}

/// Observable state model for the PurePT iPhone and iPad application shell.
@MainActor
@Observable
final class MobileShellModel {
  let appVersion: String
  let operatingSystemName: String
  let usesStubBackend: Bool
  let transferBrowser: RemoteTransferBrowser
  let fleetCoordinator: MobileFleetTransferCoordinator
  let taskController: RemoteTaskController
  let batchCoordinator: MobileBatchActionCoordinator
  let askController: MobileAskPurePTController
  private(set) var autoCategoryRules: [MobileAutoCategoryRule] = []
  // Each WindowGroup scene keeps its token alive for the lifetime of its shell.
  final class InspectorOwner {}
  private(set) weak var inspectorOwner: InspectorOwner?
  private(set) var inspectedTask: ScopedTorrentID?

  /// Canonical torrent ID of the currently inspected task, if any.
  var inspectedTorrentID: TorrentID? {
    inspectedTask?.torrentID
  }

  private(set) var appearanceMode: MobileAppearanceMode
  private(set) var languageMode: AppLanguageMode
  private(set) var ptSafeModeEnabled: Bool
  private(set) var hitAndRunPolicy: HitAndRunPolicy
  private(set) var ptSafeAssessment: PTSafeModeAssessment
  private(set) var isCheckingPTSafeMode: Bool = false
  private(set) var isEnforcingPTSafeMode: Bool = false
  private(set) var lastSessionConfig: SessionConfig?

  let proEntitlement: MobileProEntitlementController
  private let enableAutomaticEntitlementRefresh: Bool
  private var freeServerID: UUID? {
    didSet { environment.store.mobileFreeProfileID = freeServerID }
  }

  var purchaseState: MobilePurchaseState { proEntitlement.snapshot.purchaseState }

  /// After losing Pro, the previous active server remains usable until a Free choice is made.
  var needsFreeServerSelection: Bool {
    !hasProAccess && savedServers.count > 1
      && freeServerID != activeServerID
  }

  /// True when Mobile Pro features (multi-server switching and combined view) are unlocked.
  var hasProAccess: Bool {
    purchaseState.hasProAccess
  }

  /// Non-secret config store for opt-in external AI providers (kept separate from StoreKit).
  var externalAIConfigStore: AskPurePTExternalProviderConfigStore {
    environment.externalAIConfigStore
  }

  /// Keychain-backed credential store for opt-in external AI provider API keys.
  var externalAICredentialStore: AskPurePTExternalProviderCredentialStore {
    environment.externalAICredentialStore
  }

  /// HTTP transport used for synthetic external provider connection tests.
  var externalAIHTTPTransport: any AskPurePTExternalHTTPTransport {
    environment.externalAIHTTPTransport
  }

  private(set) var resourceStatus: MobileCoreResourceStatus
  private(set) var probeState: BackendProbeState = .idle

  private var importServerGeneration: UInt64 = 0
  private var importRevisions: [UUID: UUID] = [:]
  private(set) var savedServers: [SavedServerState] = [] {
    didSet {
      // A preview survives unrelated edits, but cannot revive after an edit and revert.
      let previous = Dictionary(uniqueKeysWithValues: oldValue.map { ($0.id, $0) })
      var revisions: [UUID: UUID] = [:]
      for server in savedServers {
        if let old = previous[server.id],
          old.hasStoredPassword == server.hasStoredPassword,
          old.credentialLoadWarning == server.credentialLoadWarning,
          old.redactedEndpoint == server.redactedEndpoint,
          old.profile.matchesImportDestination(of: server.profile)
        {
          revisions[server.id] = importRevisions[server.id]
        } else {
          revisions[server.id] = UUID()
        }
      }
      importRevisions = revisions
      fleetSafetyInvalidations = fleetSafetyInvalidations.filter { revisions[$0.key] != nil }
    }
  }
  private(set) var activeServerID: UUID? {
    didSet {
      if oldValue != activeServerID { importServerGeneration &+= 1 }
    }
  }
  private(set) var transferScope: MobileTransferScope?
  private(set) var storeLoadError: String?
  private(set) var serverTestStatesByID: [UUID: MobileServerTestState] = [:]
  private(set) var lastActionError: String?

  /// Currently active server snapshot, preserving single-server compatibility across views.
  var savedServer: SavedServerState? {
    guard let activeServerID else { return savedServers.first }
    return savedServers.first(where: { $0.id == activeServerID }) ?? savedServers.first
  }

  /// True when the multi-server combined view is currently active under Mobile Pro.
  var isCombinedViewActive: Bool {
    hasProAccess && transferScope == .combined && !savedServers.isEmpty
  }

  /// Servers eligible as import destinations for the active entitlement tier.
  var availableImportServers: [SavedServerState] {
    if hasProAccess {
      return savedServers.filter { $0.credentialLoadWarning == nil }
    }
    guard let saved = savedServer, saved.credentialLoadWarning == nil else { return [] }
    return [saved]
  }

  /// Test connectivity state for the currently active server.
  var serverTestState: MobileServerTestState {
    guard let id = savedServer?.id else { return .idle }
    return serverTestStatesByID[id] ?? .idle
  }

  private let environment: MobileAppEnvironment
  private let serverController: SingleServerProfileController
  private var sceneActivity: TransferSceneActivity = .inactive
  private var needsInitialServerLoad = true
  private var scopeGeneration: UInt64 = 0
  private var serverTestTokens: [UUID: UUID] = [:]
  private var ptSafeGeneration: UInt64 = 0
  private var fleetSafetyInvalidations: [UUID: Date] = [:]
  private var lastErrorCategory: DiagnosticErrorCategory = .none

  /// Resolves the iOS app version from `CFBundleShortVersionString`, including custom
  /// Personal Team bundle identifiers, falling back to `PurePTBuildInfo.resolveVersion()`.
  nonisolated static func resolveAppVersion(
    bundleIdentifier: String? = Bundle.main.bundleIdentifier,
    infoDictionary: [String: Any]? = Bundle.main.infoDictionary
  ) -> String {
    if let rawVersion = infoDictionary?["CFBundleShortVersionString"] as? String {
      let trimmed = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
      let core = trimmed.prefix { $0 != "-" && $0 != "+" }
      if core.split(separator: ".").count == 3,
        !trimmed.hasPrefix("v"),
        !trimmed.hasPrefix("V"),
        SemanticVersion(trimmed) != nil
      {
        return trimmed
      }
    }
    return PurePTBuildInfo.resolveVersion(
      bundleIdentifier: bundleIdentifier,
      infoDictionary: infoDictionary
    )
  }

  /// Initializes the shell model against the supplied environment.
  init(
    environment: MobileAppEnvironment = .live(),
    deferServerLoadUntilActive: Bool = false,
    enableAutomaticEntitlementRefresh: Bool = true
  ) {
    self.environment = environment
    self.enableAutomaticEntitlementRefresh = enableAutomaticEntitlementRefresh
    self.serverController = environment.makeServerController()
    let loadedPTSafe = environment.store.isPTSafeModeEnabled()
    let loadedHRPolicy = environment.store.loadHitAndRunPolicy()
    let loadedAppearance = MobileAppearanceMode.fromPersisted(
      rawValue: environment.store.loadAppearanceModeRawValue()
    )
    let loadedLanguage = environment.store.loadLanguageMode()
    if environment.syncGlobalLanguageMode {
      L10n.setLanguageMode(loadedLanguage)
    }
    self.proEntitlement = MobileProEntitlementController(
      store: environment.store,
      storeClient: environment.proStoreClient,
      sharedMirror: environment.sharedEntitlementMirror
    )
    self.appearanceMode = loadedAppearance
    self.languageMode = loadedLanguage
    self.ptSafeModeEnabled = loadedPTSafe
    self.hitAndRunPolicy = loadedHRPolicy
    self.ptSafeAssessment = PTSafeModeEvaluator.noServer(policyEnabled: loadedPTSafe)
    self.transferBrowser = RemoteTransferBrowser(
      backendFactory: environment.backendFactory,
      initialSceneActivity: .inactive,
      hitAndRunPolicy: loadedHRPolicy
    )
    self.fleetCoordinator = MobileFleetTransferCoordinator(
      fleetMonitor: environment.makeFleetMonitor()
    )
    self.taskController = RemoteTaskController()
    self.batchCoordinator = MobileBatchActionCoordinator()
    self.askController = MobileAskPurePTController(
      store: environment.store,
      backendFactory: environment.backendFactory,
      hasProAccess: self.proEntitlement.snapshot.purchaseState.hasProAccess,
      externalConfigStore: environment.externalAIConfigStore,
      externalCredentialStore: environment.externalAICredentialStore,
      externalHTTPTransport: environment.externalAIHTTPTransport
    )
    self.autoCategoryRules = Self.sortedRules(environment.store.loadMobileAutoCategoryRules())
    self.appVersion = Self.resolveAppVersion()
    self.operatingSystemName = CorePlatformAdapter.operatingSystemName
    self.usesStubBackend = environment.usesStubBackendByDefault
    self.resourceStatus = environment.resourceChecker()
    var hadProAccess = hasProAccess
    self.proEntitlement.onEntitlementStatusChange = { [weak self] _ in
      guard let self else { return }
      // The inline upgrade must not discard an active Free import. Losing access
      // still invalidates every draft, even if Pro is subsequently restored.
      if hadProAccess && !hasProAccess { importServerGeneration &+= 1 }
      hadProAccess = hasProAccess
      entitlementDidChange()
    }
    self.batchCoordinator.resolveServer = { [weak self] serverID in
      await MainActor.run {
        guard let self,
          let saved = self.savedServers.first(where: { $0.id == serverID })
        else {
          return nil
        }
        if let warning = saved.credentialLoadWarning {
          return MobileBatchResolvedServer(
            profile: saved.profile,
            credentialLoadWarning: warning,
            backend: nil
          )
        }
        let backend = self.environment.backendFactory(saved.profile)
        return MobileBatchResolvedServer(
          profile: saved.profile,
          credentialLoadWarning: nil,
          backend: backend
        )
      }
    }
    self.batchCoordinator.serverIsCurrent = { [weak self] profile in
      guard let self, hasProAccess,
        let saved = savedServers.first(where: { $0.id == profile.id }),
        saved.credentialLoadWarning == nil
      else { return false }
      return saved.profile.fleetConnectionToken == profile.fleetConnectionToken
    }
    self.batchCoordinator.safetyGuardProvider = { [weak self] in
      self?.makeSafetyGuard() ?? MobileSafetyGuard()
    }
    self.batchCoordinator.onAfterExecution = { [weak self] affectedServerIDs in
      guard let self else { return }
      if self.isCombinedViewActive {
        for serverID in affectedServerIDs {
          await self.fleetCoordinator.refreshServer(id: serverID, forceSessionFetch: true)
        }
      } else if let activeID = self.activeServerID, affectedServerIDs.contains(activeID) {
        await self.transferBrowser.refreshNow(forceFullSync: true)
      }
    }
    self.taskController.safetyGuardProvider = { [weak self] in
      self?.makeSafetyGuard() ?? MobileSafetyGuard()
    }
    self.taskController.onAfterMutation = { [weak self] in
      guard let self else { return }
      let mutatedServerID = self.inspectedTask?.serverID
      if self.isCombinedViewActive, let mutatedServerID {
        await self.fleetCoordinator.refreshServer(id: mutatedServerID, forceSessionFetch: true)
      } else if self.activeServerID == mutatedServerID {
        await self.transferBrowser.refreshNow(forceFullSync: true)
      }
    }
    transferBrowser.onSessionChange = { [weak self] in
      self?.syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
    }
    transferBrowser.onRefreshFailure = { [weak self] in
      self?.syncPTSafeAssessmentForCurrentServer(
        resetToUnchecked: true, preserveSessionRequest: true)
    }
    fleetCoordinator.onSafetyInvalidated = { [weak self] id, updatedAt in
      guard let self, self.isCombinedViewActive else { return }
      // A probe may already have read the session but still be waiting for statistics.
      self.fleetSafetyInvalidations[id] = updatedAt
      if case .succeeded(let summary) = self.serverTestStatesByID[id],
        self.isSuperseded(summary, for: id)
      {
        self.serverTestStatesByID[id] = .idle
      }
      guard id == self.activeServerID, self.ptSafeAssessment.isVerified else { return }
      // A queued fleet update must not supersede a newer direct check.
      if let checkedAt = self.ptSafeAssessment.checkedAt, updatedAt < checkedAt {
        return
      }
      self.syncPTSafeAssessmentForCurrentServer(
        resetToUnchecked: true, preserveSessionRequest: true)
    }
    // A background App Intent launch must not recover journals or migrate credentials.
    if !deferServerLoadUntilActive { reloadSavedServer() }
  }

  /// Forwards app foreground/background transitions to the active transfer browser.
  func handleSceneActivity(_ activity: TransferSceneActivity) {
    sceneActivity = activity
    if activity == .active && needsInitialServerLoad { reloadSavedServer() }
    if activity == .background {
      syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
      syncSharedExtensionState()
    }
    if activity == .active && enableAutomaticEntitlementRefresh {
      Task {
        await proEntitlement.refreshEntitlements()
      }
    }
    if isCombinedViewActive {
      transferBrowser.setSceneActivity(.inactive)
      fleetCoordinator.setSceneActivity(activity)
    } else {
      fleetCoordinator.setSceneActivity(.inactive)
      transferBrowser.setSceneActivity(activity)
    }
  }

  /// Starts StoreKit transaction monitoring, loads localized product pricing, and checks status.
  func startProEntitlementMonitoring() async {
    proEntitlement.startObservingTransactions()
    async let productLoad: Void = proEntitlement.loadProduct()
    async let statusCheck: Void = proEntitlement.refreshEntitlements()
    _ = await (productLoad, statusCheck)
  }

  private func entitlementDidChange() {
    if hasProAccess { freeServerID = nil }
    scopeGeneration &+= 1
    askController.handleEntitlementChange(hasProAccess: hasProAccess)

    if !hasProAccess {
      batchCoordinator.cancel()
      if transferScope == .combined {
        if let activeID = savedServer?.id {
          activeServerID = activeID
          transferScope = .singleServer(activeID)
        } else {
          transferScope = nil
        }
        fleetCoordinator.deactivate()
        if inspectedTask?.serverID != activeServerID {
          resetInspector()
        }
        syncTransferBrowserServer(resetPTSafeToUnchecked: true)
      } else if let inspected = inspectedTask, inspected.serverID != activeServerID {
        resetInspector()
      }
    }
    syncAskScope()
  }

  private func syncAskScope() {
    let authorized = Set(savedServers.map(\.id))
    let combined = isCombinedViewActive
    let serverID = combined ? nil : activeServerID
    let serverName = combined ? nil : savedServer?.redactedName
    let serverTokens =
      savedServers
      .sorted { $0.id.uuidString < $1.id.uuidString }
      .map { "\($0.id.uuidString):\($0.profile.fleetConnectionToken):\($0.redactedName)" }
      .joined(separator: "|")
    let policyJSON =
      (try? JSONEncoder().encode(hitAndRunPolicy)).flatMap {
        String(data: $0, encoding: .utf8)
      } ?? ""
    let fingerprint = "\(serverTokens)#\(policyJSON)"
    askController.handleScopeChange(
      serverID: serverID,
      isCombined: combined,
      serverName: serverName,
      authorizedServerIDs: authorized,
      connectionFingerprint: fingerprint
    )
  }

  /// Applies a strictly read-only Ask PurePT card action and returns whether it succeeded.
  @discardableResult
  func applyAskPurePTAction(
    _ action: MobileAskPurePTCardAction,
    navigation: MobileShellNavigationState,
    owner: InspectorOwner
  ) -> Bool {
    switch action {
    case .openFilteredList(let filter, let searchText):
      if isCombinedViewActive {
        // Combined view does not support `.hitAndRun` filtering; route to Safety instead.
        if filter == .hitAndRun {
          navigation.selectSection(.safety)
          return true
        }
        fleetCoordinator.setServerFilter(nil)
        if let filter {
          fleetCoordinator.setFilter(filter)
        }
        fleetCoordinator.setSearchQuery(searchText ?? "")
      } else {
        if let filter {
          transferBrowser.setFilter(filter)
        }
        transferBrowser.setSearchQuery(searchText ?? "")
      }
      navigation.selectSection(.transfers)
      return true
    case .openTask(let scopedID):
      guard inspectTask(serverID: scopedID.serverID, torrentID: scopedID.torrentID, owner: owner)
      else {
        reportActionError(
          L10n.string(
            "This task is not currently loaded. Refresh transfers and try again."
          )
        )
        return false
      }
      navigation.selectSection(.transfers)
      navigation.selectTask(scopedID)
      return true
    case .openSafety:
      navigation.selectSection(.safety)
      return true
    case .applyStandardSearch(let query):
      if isCombinedViewActive {
        fleetCoordinator.setServerFilter(nil)
        fleetCoordinator.setFilter(.all)
        fleetCoordinator.setSearchQuery(query)
      } else {
        transferBrowser.setFilter(.all)
        transferBrowser.setSearchQuery(query)
      }
      navigation.selectSection(.transfers)
      return true
    }
  }

  /// Switches to a specific saved server, updating persisted selection for Free and Pro tiers.
  @discardableResult
  func switchToServer(id: UUID) -> Bool {
    guard savedServers.contains(where: { $0.id == id }) else { return false }
    guard hasProAccess || needsFreeServerSelection || id == activeServerID else { return false }
    do {
      try serverController.selectActiveServer(id: id)
      if !hasProAccess { freeServerID = id }
    } catch {
      lastActionError = SafetyRedactor.redactError(error)
      return false
    }

    scopeGeneration &+= 1
    importServerGeneration &+= 1
    if serverTestStatesByID[id] == .testing {
      serverTestTokens.removeValue(forKey: id)
      serverTestStatesByID[id] = .idle
    }
    resetInspector()
    fleetCoordinator.deactivate()
    activeServerID = id
    transferScope = .singleServer(id)
    syncTransferBrowserServer(resetPTSafeToUnchecked: true)
    syncSharedExtensionState()
    syncAskScope()
    return true
  }

  /// Activates the multi-server combined view (requires Mobile Pro).
  @discardableResult
  func switchToCombinedView() -> Bool {
    guard hasProAccess, !savedServers.isEmpty else { return false }
    scopeGeneration &+= 1
    importServerGeneration &+= 1
    resetInspector()
    transferScope = .combined
    transferBrowser.configureServer(nil)
    transferBrowser.setSceneActivity(.inactive)
    fleetCoordinator.activate(servers: savedServers, sceneActivity: sceneActivity)
    syncAskScope()
    return true
  }

  /// Returns connectivity test state for `serverID`.
  func serverTestState(for serverID: UUID) -> MobileServerTestState {
    serverTestStatesByID[serverID] ?? .idle
  }

  /// Returns whether `owner` may currently open or switch the inspected transfer.
  func canInspectTask(for owner: InspectorOwner) -> Bool {
    (inspectorOwner == nil || inspectorOwner === owner) && !taskController.isCommandPending
  }

  /// Opens the single-task inspector for `torrentID` on the currently active server.
  func inspectTask(torrentID: TorrentID, owner: InspectorOwner) -> Bool {
    guard let serverID = savedServer?.id else { return false }
    return inspectTask(serverID: serverID, torrentID: torrentID, owner: owner)
  }

  /// Opens the single-task inspector strictly bound to `serverID` and `torrentID`.
  func inspectTask(serverID: UUID, torrentID: TorrentID, owner: InspectorOwner) -> Bool {
    guard canInspectTask(for: owner),
      isCombinedViewActive || serverID == activeServerID,
      let saved = savedServers.first(where: { $0.id == serverID }),
      saved.credentialLoadWarning == nil
    else { return false }

    let scopedID = ScopedTorrentID(serverID: serverID, torrentID: torrentID)
    if inspectorOwner === owner && inspectedTask == scopedID
      && taskController.detail?.id == torrentID
      && taskController.detail?.serverID == serverID
    {
      return true
    }

    let initialTorrent: Torrent?
    if isCombinedViewActive {
      initialTorrent = nil
      fleetCoordinator.selectTask(scopedID)
    } else {
      guard let loaded = transferBrowser.torrent(for: torrentID) else { return false }
      initialTorrent = loaded
      transferBrowser.selectTorrent(torrentID)
    }

    inspectorOwner = owner
    inspectedTask = scopedID
    let backend = environment.backendFactory(saved.profile)
    taskController.open(
      torrentID: torrentID,
      initialTorrent: initialTorrent,
      server: saved.profile,
      backend: backend
    )
    return true
  }

  func dismissInspector(owner: InspectorOwner) {
    guard inspectorOwner === owner else { return }
    resetInspector()
  }

  /// Returns whether side-by-side Ask PurePT is blocked by a pending inspector command.
  func isSideBySideAskBlocked(
    layoutMode: MobileAskPurePTLayoutMode,
    owner: InspectorOwner
  ) -> Bool {
    guard layoutMode == .sideBySide, hasProAccess else { return false }
    return inspectorOwner === owner && inspectedTask != nil && taskController.isCommandPending
  }

  /// Opens Ask PurePT while keeping an iPad inspector open if it owns a pending command.
  @discardableResult
  func openAskPurePT(
    askLayoutMode: MobileAskPurePTLayoutMode,
    navigation: MobileShellNavigationState,
    owner: InspectorOwner
  ) -> Bool {
    guard hasProAccess else {
      navigation.presentProUpgrade()
      return false
    }
    if askLayoutMode == .sideBySide {
      guard !isSideBySideAskBlocked(layoutMode: askLayoutMode, owner: owner) else {
        return false
      }
      navigation.clearInspectedTask()
      dismissInspector(owner: owner)
    }
    navigation.selectSection(.transfers)
    askController.isPresented = true
    return true
  }

  /// Polling can clear selection while the removal sheet owns the presentation.
  func shouldCloseAfterRemovalSheet(for owner: InspectorOwner, taskID: TorrentID) -> Bool {
    guard inspectorOwner === owner, inspectedTorrentID == taskID,
      taskController.removalConfirmation == nil
    else { return false }
    if isCombinedViewActive {
      return taskController.didRemoveInspectedTask || fleetCoordinator.selectedScopedID == nil
    }
    return taskController.didRemoveInspectedTask || transferBrowser.selectedTorrentID == nil
  }

  private func resetInspector() {
    taskController.close()
    inspectorOwner = nil
    inspectedTask = nil
    transferBrowser.selectTorrent(nil)
    fleetCoordinator.selectTask(nil)
  }

  /// Persists the preferred appearance mode for all scenes and sheets.
  func setAppearanceMode(_ mode: MobileAppearanceMode) {
    guard appearanceMode != mode else { return }
    appearanceMode = mode
    environment.store.setAppearanceModeRawValue(mode.rawValue)
    syncSharedExtensionState()
  }

  /// Persists the preferred language mode and refreshes localized presentations in place.
  func setLanguageMode(_ mode: AppLanguageMode) {
    guard languageMode != mode else { return }
    languageMode = mode
    environment.store.setLanguageMode(mode)
    if environment.syncGlobalLanguageMode {
      L10n.setLanguageMode(mode)
      applyLocalizedRefresh()
    } else {
      L10n.withLanguageMode(mode) {
        applyLocalizedRefresh()
      }
    }
    syncSharedExtensionState()
  }

  private func applyLocalizedRefresh() {
    resourceStatus = environment.resourceChecker()
    transferBrowser.refreshLocalization()
    fleetCoordinator.refreshLocalization()
    taskController.refreshLocalization()
    proEntitlement.refreshLocalization()
    for server in savedServers {
      if case .failed(let previous) = serverTestStatesByID[server.id] {
        let localized = ServerConnectionErrorClassifier.relocalized(previous, for: server.profile)
        serverTestStatesByID[server.id] = .failed(localized)
        if server.id == savedServer?.id,
          ptSafeAssessment.state == .unavailable(.disconnected(message: previous.message))
        {
          ptSafeAssessment = PTSafeModeEvaluator.evaluate(
            session: nil,
            capabilities: server.profile.capabilities,
            engine: server.profile.engine,
            policyEnabled: ptSafeModeEnabled,
            unavailableReason: .disconnected(message: localized.message)
          )
        }
      }
    }
  }

  /// Builds a purchase-state-independent `MobileSafetyGuard` from the current local policies.
  func makeSafetyGuard(purchaseState: MobilePurchaseState? = nil) -> MobileSafetyGuard {
    MobileSafetyGuard(
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      purchaseState: purchaseState ?? self.purchaseState
    )
  }

  /// Builds a reusable import coordinator strictly bound to `targetProfile` (or active server).
  func makeImportCoordinator(
    for targetProfile: ServerProfile? = nil,
    entryPoint: SafetyEntryPoint = .manualImport
  ) -> MobileTorrentImportCoordinator {
    let generation = importServerGeneration
    let pinnedID = targetProfile?.id ?? savedServer?.id
    // A later upgrade must not activate a coordinator for a previously unavailable server.
    let revision = pinnedID.flatMap { id in
      availableImportServers.contains { $0.id == id } ? importRevisions[id] : nil
    }
    return MobileTorrentImportCoordinator(
      backendFactory: environment.backendFactory,
      safetyGuardProvider: { [weak self] in
        self?.makeSafetyGuard() ?? MobileSafetyGuard()
      },
      entryPoint: entryPoint,
      profileIsCurrent: { [weak self] profile in
        guard let self,
          generation == self.importServerGeneration,
          profile.id == pinnedID,
          let revision, self.importRevisions[profile.id] == revision,
          self.hasProAccess || profile.id == self.activeServerID,
          let saved = self.savedServers.first(where: { $0.id == profile.id }),
          saved.credentialLoadWarning == nil
        else { return false }
        return saved.profile.matchesImportDestination(of: profile)
      },
      autoCategoryRulesProvider: { [weak self] in
        self?.autoCategoryRules ?? []
      },
      enableAutoClassificationProvider: { [weak self] in
        self?.hasProAccess ?? false
      }
    )
  }

  /// Adds a validated remote directory preset for `serverID` (requires Mobile Pro).
  func addDirectoryPreset(_ rawPath: String, to serverID: UUID) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    let manager = MobileDirectoryPresetManager(store: environment.store)
    let updated = try manager.addPreset(rawPath, to: serverID)
    applyUpdatedPresets(updated, to: serverID)
  }

  /// Replaces an existing remote directory preset for `serverID` (requires Mobile Pro).
  func editDirectoryPreset(oldPath: String, to rawNewPath: String, for serverID: UUID) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    let manager = MobileDirectoryPresetManager(store: environment.store)
    let updated = try manager.editPreset(oldPath: oldPath, to: rawNewPath, for: serverID)
    applyUpdatedPresets(updated, to: serverID)
  }

  /// Deletes a remote directory preset from `serverID` (requires Mobile Pro).
  func deleteDirectoryPreset(_ path: String, from serverID: UUID) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    let manager = MobileDirectoryPresetManager(store: environment.store)
    let updated = try manager.deletePreset(path, from: serverID)
    applyUpdatedPresets(updated, to: serverID)
  }

  private func applyUpdatedPresets(_ presets: [String], to serverID: UUID) {
    guard let index = savedServers.firstIndex(where: { $0.id == serverID }) else { return }
    var profile = savedServers[index].profile
    profile.downloadDirPresets = presets
    savedServers[index] = SavedServerState(
      profile: profile,
      hasStoredPassword: savedServers[index].hasStoredPassword,
      credentialLoadWarning: savedServers[index].credentialLoadWarning,
      redactedEndpoint: savedServers[index].redactedEndpoint
    )
    if transferScope == .combined && hasProAccess {
      fleetCoordinator.updateServers(savedServers)
    } else if activeServerID == serverID {
      transferBrowser.updateDirectoryPresets(presets)
    }
    syncSharedExtensionState()
  }

  private static func sortedRules(_ rules: [MobileAutoCategoryRule]) -> [MobileAutoCategoryRule] {
    rules.enumerated().sorted { lhs, rhs in
      if lhs.element.priority != rhs.element.priority {
        return lhs.element.priority < rhs.element.priority
      }
      return lhs.offset < rhs.offset
    }.map(\.element)
  }

  /// Creates or updates a mobile automatic category/label rule (requires Mobile Pro).
  func upsertAutoCategoryRule(_ rule: MobileAutoCategoryRule) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    try rule.validate()
    var next = autoCategoryRules
    if let index = next.firstIndex(where: { $0.id == rule.id }) {
      next[index] = rule
    } else {
      next.append(rule)
    }
    next = Self.sortedRules(next)
    try environment.store.saveMobileAutoCategoryRules(next)
    autoCategoryRules = next
    syncSharedExtensionState()
  }

  /// Deletes a mobile automatic category/label rule by ID (requires Mobile Pro).
  func deleteAutoCategoryRule(id: UUID) throws {
    try deleteAutoCategoryRules(ids: [id])
  }

  /// Atomically deletes multiple mobile automatic category/label rules by ID.
  func deleteAutoCategoryRules(ids: Set<UUID>) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    guard !ids.isEmpty else { return }
    var next = autoCategoryRules
    next.removeAll { ids.contains($0.id) }
    try environment.store.saveMobileAutoCategoryRules(next)
    autoCategoryRules = next
    syncSharedExtensionState()
  }

  /// Toggles whether a mobile automatic category/label rule is enabled (requires Mobile Pro).
  func setAutoCategoryRuleEnabled(id: UUID, enabled: Bool) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    var next = autoCategoryRules
    guard let index = next.firstIndex(where: { $0.id == id }) else { return }
    next[index].isEnabled = enabled
    try environment.store.saveMobileAutoCategoryRules(next)
    autoCategoryRules = next
    syncSharedExtensionState()
  }

  /// Reorders automatic category/label rules and updates priorities deterministically.
  func moveAutoCategoryRules(fromOffsets source: IndexSet, toOffset destination: Int) throws {
    guard hasProAccess else { throw MobileDirectoryPresetError.proRequired }
    var next = autoCategoryRules
    let moving = source.sorted().compactMap { index -> MobileAutoCategoryRule? in
      next.indices.contains(index) ? next[index] : nil
    }
    for index in source.sorted(by: >) where next.indices.contains(index) {
      next.remove(at: index)
    }
    let adjustedDestination = max(
      0,
      min(next.count, destination - source.filter { $0 < destination }.count)
    )
    next.insert(contentsOf: moving, at: adjustedDestination)
    for index in next.indices {
      next[index].priority = (index + 1) * 10
    }
    try environment.store.saveMobileAutoCategoryRules(next)
    autoCategoryRules = next
    syncSharedExtensionState()
  }

  /// Starts a Pro-gated batch preview if allowed; returns `false` when Pro upgrade is required.
  @discardableResult
  func requestBatchAction(
    _ action: MobileBatchAction,
    targets: [MobileBatchTarget]
  ) -> Bool {
    guard hasProAccess else { return false }
    guard !targets.isEmpty else { return true }
    Task {
      await batchCoordinator.preparePreview(action: action, targets: targets)
    }
    return true
  }

  /// Mirrors credential-free configuration to the Share Extension App Group when available.
  func syncSharedExtensionState() {
    guard !needsInitialServerLoad, environment.sharedExtensionStateMirror.isEnabled else { return }
    let records = savedServers.map { environment.store.shareServerRecord(for: $0) }
    let snapshot = MobileShareExtensionSharedState(
      updatedAt: Date(),
      servers: records,
      selectedServerID: savedServer?.id,
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      autoCategoryRules: autoCategoryRules.filter { rule in
        // Drop the whole rule. Removing a sensitive predicate could broaden its matches.
        let fields = [
          rule.name, rule.category, rule.fallbackLabelWhenCategoryUnsupported,
          rule.directoryPreset,
        ].compactMap { $0 }
        return (fields + rule.labels + rule.nameKeywords).allSatisfy {
          MobileTorrentImporter.displayText($0, secrets: []) == $0
        }
      },
      languageMode: languageMode,
      appearanceModeRawValue: appearanceMode.rawValue,
      isHostStoreUnavailable: storeLoadError != nil
    )
    environment.sharedExtensionStateMirror.saveState(snapshot)
  }

  /// Builds a credential-free cross-process server summary for shared surfaces.
  func makeCrossProcessServerSummary() -> RedactedCrossProcessServerSummary? {
    guard let saved = savedServer else { return nil }
    return RedactedCrossProcessServerSummary.from(
      profile: saved.profile,
      ptSafeAssessment: ptSafeAssessment
    )
  }

  /// Aligned PT Safe Mode policy and daemon status displayed in Settings → Diagnostics.
  struct DiagnosticsPTSafeStatus: Equatable, Sendable {
    let policyEnabled: Bool
    let policyLabel: String
    let policySymbolName: String
    let daemonBadgeTitle: String
    let daemonSymbolName: String
    let isDaemonVerified: Bool
    let isDaemonUnsafe: Bool
  }

  private func diagnosticsConnectionAndSafetyState() -> (
    connectionKind: DiagnosticConnectionKind,
    isDaemonPTSafe: Bool?
  ) {
    let connectionKind: DiagnosticConnectionKind
    if isCheckingPTSafeMode || serverTestState == .testing {
      connectionKind = .connecting
    } else if ptSafeAssessment.isVerified || ptSafeAssessment.isUnsafe {
      connectionKind = .connected
    } else {
      connectionKind = .disconnected
    }
    let isDaemonPTSafe: Bool?
    switch ptSafeAssessment.state {
    case .verified: isDaemonPTSafe = true
    case .unsafe: isDaemonPTSafe = false
    case .unavailable: isDaemonPTSafe = nil
    }
    return (connectionKind, isDaemonPTSafe)
  }

  /// Returns PT Safe Mode policy and daemon status from the same state as `sanitizedDiagnostics`.
  var diagnosticsPTSafeStatus: DiagnosticsPTSafeStatus {
    let (connectionKind, _) = diagnosticsConnectionAndSafetyState()
    let isChecking = connectionKind == .connecting
    return DiagnosticsPTSafeStatus(
      policyEnabled: ptSafeModeEnabled,
      policyLabel: ptSafeModeEnabled ? L10n.string("Enabled") : L10n.string("Disabled"),
      policySymbolName: ptSafeModeEnabled ? "lock.shield.fill" : "exclamationmark.shield",
      daemonBadgeTitle: isChecking ? L10n.string("Checking...") : ptSafeAssessment.badgeTitle,
      daemonSymbolName: isChecking ? "arrow.triangle.2.circlepath" : ptSafeAssessment.symbolName,
      isDaemonVerified: isChecking ? false : ptSafeAssessment.isVerified,
      isDaemonUnsafe: isChecking ? false : ptSafeAssessment.isUnsafe
    )
  }

  /// Returns allowlisted, redacted diagnostics suitable for display and bug reports.
  var sanitizedDiagnostics: SanitizedDiagnostics {
    let buildNumber =
      (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
    let profile = savedServer?.profile
    let profileKind: DaemonProfileKind = profile?.isLocal == true ? .local : .remote
    let (connectionKind, isDaemonPTSafe) = diagnosticsConnectionAndSafetyState()
    let input = DiagnosticsInput(
      appVersion: appVersion,
      appBuildNumber: buildNumber.isEmpty ? "1" : buildNumber,
      environment: DiagnosticsEnvironment.current(),
      profileKind: profileKind,
      engineKind: profile?.engine ?? .transmission,
      connectionKind: connectionKind,
      daemonVersion: ptSafeAssessment.daemonVersion ?? lastSessionConfig?.version,
      rpcVersion: lastSessionConfig?.rpcVersion,
      ptSafeModeEnabled: ptSafeModeEnabled,
      isDaemonPTSafe: isDaemonPTSafe,
      appearanceLabel: appearanceMode.diagnosticsLabel,
      viewModeLabel: isCombinedViewActive ? "Mobile Combined List" : "Mobile List",
      lastErrorCategory: lastErrorCategory
    )
    return DiagnosticsBuilder.build(from: input)
  }

  /// Persists the PT Safe Mode preference and updates the current assessment policy flag.
  func setPTSafeModeEnabled(_ enabled: Bool) {
    guard ptSafeModeEnabled != enabled else { return }
    _ = advancePTSafeGeneration()
    ptSafeModeEnabled = enabled
    environment.store.setPTSafeModeEnabled(enabled)
    ptSafeAssessment = PTSafeModeAssessment(
      state: ptSafeAssessment.state,
      engine: ptSafeAssessment.engine,
      policyEnabled: enabled,
      protocols: ptSafeAssessment.protocols,
      checkedAt: ptSafeAssessment.checkedAt,
      daemonVersion: ptSafeAssessment.daemonVersion,
      canEnforce: ptSafeAssessment.canEnforce,
      lastErrorMessage: ptSafeAssessment.lastErrorMessage
    )
    syncSharedExtensionState()
  }

  /// Persists an updated local H&R policy and syncs row evaluations and filters immediately.
  @discardableResult
  func updateHitAndRunPolicy(_ policy: HitAndRunPolicy) -> Bool {
    do {
      try environment.store.saveHitAndRunPolicy(policy)
      hitAndRunPolicy = policy
      transferBrowser.updateHitAndRunPolicy(policy)
      taskController.refreshPolicyPresentation()
      syncSharedExtensionState()
      syncAskScope()
      return true
    } catch {
      lastActionError = SafetyRedactor.redactError(error)
      return false
    }
  }

  /// Applies a built-in H&R preset to the default local rule.
  @discardableResult
  func applyHitAndRunPreset(_ preset: HitAndRunPreset) -> Bool {
    var next = hitAndRunPolicy
    next.defaultRule = preset.rule
    return updateHitAndRunPolicy(next)
  }

  /// Adds or updates a local per-tracker H&R rule override, normalizing away URLs and passkeys.
  @discardableResult
  func upsertHitAndRunOverride(
    trackerHost rawHost: String,
    rule: HitAndRunRule,
    existingID: UUID? = nil
  ) -> Bool {
    let normalizedHost = TrackerHitAndRunOverride.normalizeHost(rawHost)
    guard !normalizedHost.isEmpty else {
      lastActionError = L10n.string("Enter a valid tracker hostname or IP address.")
      return false
    }
    var next = hitAndRunPolicy
    if let existingID,
      let index = next.trackerOverrides.firstIndex(where: { $0.id == existingID })
    {
      guard
        !next.trackerOverrides.contains(where: {
          $0.id != existingID && $0.trackerHost == normalizedHost
        })
      else {
        lastActionError = L10n.string("A rule for this tracker already exists.")
        return false
      }
      next.trackerOverrides[index] = TrackerHitAndRunOverride(
        id: existingID,
        trackerHost: normalizedHost,
        rule: rule
      )
    } else if let index = next.trackerOverrides.firstIndex(where: {
      $0.trackerHost == normalizedHost
    }) {
      next.trackerOverrides[index].rule = rule
    } else {
      next.trackerOverrides.append(
        TrackerHitAndRunOverride(trackerHost: normalizedHost, rule: rule)
      )
    }
    return updateHitAndRunPolicy(next)
  }

  /// Removes a local per-tracker H&R rule override by identifier.
  @discardableResult
  func removeHitAndRunOverride(id: UUID) -> Bool {
    var next = hitAndRunPolicy
    let originalCount = next.trackerOverrides.count
    next.trackerOverrides.removeAll { $0.id == id }
    guard next.trackerOverrides.count != originalCount else { return false }
    return updateHitAndRunPolicy(next)
  }

  private func advancePTSafeGeneration() -> UInt64 {
    ptSafeGeneration &+= 1
    isCheckingPTSafeMode = false
    isEnforcingPTSafeMode = false
    return ptSafeGeneration
  }

  /// Checks and optionally enforces PT Safe Mode against the currently active server backend.
  func refreshPTSafeMode(enforceIfPolicyEnabled: Bool = true) async {
    guard let saved = savedServer, saved.credentialLoadWarning == nil else {
      syncPTSafeAssessmentForCurrentServer(resetToUnchecked: false)
      return
    }
    let generation = advancePTSafeGeneration()
    let targetProfile = saved.profile
    isCheckingPTSafeMode = true
    defer {
      if generation == ptSafeGeneration {
        isCheckingPTSafeMode = false
      }
    }

    let backend = environment.backendFactory(targetProfile)
    let result = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
      using: backend,
      policyEnabled: ptSafeModeEnabled,
      enforceIfUnsafe: enforceIfPolicyEnabled,
      authorizeEnforcement: { @MainActor [weak self] in
        self?.ptSafeGeneration == generation && self?.ptSafeModeEnabled == true
      }
    )
    guard generation == ptSafeGeneration, savedServer?.profile.id == targetProfile.id else {
      return
    }
    ptSafeAssessment = result.assessment
    lastSessionConfig = result.session
    if case .unavailable(.disconnected) = result.assessment.state {
      lastErrorCategory = .networkError
    } else if result.assessment.isVerified {
      lastErrorCategory = .none
    }
  }

  /// Explicitly enforces PT Safe Mode (DHT/PEX/LPD disabled) and re-verifies daemon flags.
  func enforcePTSafeModeNow() async {
    guard let saved = savedServer, saved.credentialLoadWarning == nil else { return }
    let generation = advancePTSafeGeneration()
    let targetProfile = saved.profile
    isEnforcingPTSafeMode = true
    defer {
      if generation == ptSafeGeneration {
        isEnforcingPTSafeMode = false
      }
    }

    let backend = environment.backendFactory(targetProfile)
    let result = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
      using: backend,
      policyEnabled: true,
      enforceIfUnsafe: true,
      authorizeEnforcement: { @MainActor [weak self] in
        self?.ptSafeGeneration == generation
      }
    )
    guard generation == ptSafeGeneration, savedServer?.profile.id == targetProfile.id else {
      return
    }
    ptSafeAssessment = result.assessment
    lastSessionConfig = result.session
    if let errorMessage = result.assessment.lastErrorMessage, !result.assessment.isVerified {
      lastActionError = errorMessage
      lastErrorCategory = .rpcError
    } else if result.assessment.isVerified {
      lastErrorCategory = .none
    }
  }

  private func syncPTSafeAssessmentForCurrentServer(
    resetToUnchecked: Bool, preserveSessionRequest: Bool = false
  ) {
    if let storeLoadError {
      _ = advancePTSafeGeneration()
      lastSessionConfig = nil
      ptSafeAssessment = PTSafeModeEvaluator.evaluate(
        session: nil,
        capabilities: .transmission,
        engine: .transmission,
        policyEnabled: ptSafeModeEnabled,
        unavailableReason: .disconnected(message: SafetyRedactor.redactForLog(storeLoadError))
      )
    } else if let saved = savedServer {
      if let warning = saved.credentialLoadWarning {
        _ = advancePTSafeGeneration()
        lastSessionConfig = nil
        ptSafeAssessment = PTSafeModeEvaluator.evaluate(
          session: nil,
          capabilities: saved.profile.capabilities,
          engine: saved.profile.engine,
          policyEnabled: ptSafeModeEnabled,
          unavailableReason: .disconnected(message: SafetyRedactor.redactForLog(warning))
        )
      } else if resetToUnchecked {
        // A list failure invalidates the cached assessment but says nothing about an
        // independent session request that is still reading or enforcing the flags.
        if !preserveSessionRequest || !(isCheckingPTSafeMode || isEnforcingPTSafeMode) {
          _ = advancePTSafeGeneration()
        }
        lastSessionConfig = nil
        ptSafeAssessment = PTSafeModeEvaluator.evaluate(
          session: nil,
          capabilities: saved.profile.capabilities,
          engine: saved.profile.engine,
          policyEnabled: ptSafeModeEnabled,
          unavailableReason: .notChecked
        )
      }
    } else {
      _ = advancePTSafeGeneration()
      lastSessionConfig = nil
      ptSafeAssessment = PTSafeModeEvaluator.noServer(policyEnabled: ptSafeModeEnabled)
    }
  }

  private func syncTransferBrowserServer(resetPTSafeToUnchecked: Bool = true) {
    resetInspector()
    if let storeLoadError {
      transferBrowser.configureUnavailable(message: storeLoadError)
    } else if let saved = savedServer {
      if let warning = saved.credentialLoadWarning {
        transferBrowser.configureUnavailable(message: warning)
      } else {
        transferBrowser.configureServer(saved.profile)
      }
    } else {
      transferBrowser.configureServer(nil)
    }
    syncPTSafeAssessmentForCurrentServer(resetToUnchecked: resetPTSafeToUnchecked)
    if transferBrowser.sceneActivity != sceneActivity {
      transferBrowser.setSceneActivity(sceneActivity)
    }
  }

  /// Reloads all persisted server profiles and their isolated Keychain credential statuses.
  func reloadSavedServer() {
    needsInitialServerLoad = false
    autoCategoryRules = Self.sortedRules(environment.store.loadMobileAutoCategoryRules())
    freeServerID = hasProAccess ? nil : environment.store.mobileFreeProfileID
    scopeGeneration &+= 1
    serverTestTokens.removeAll()
    serverTestStatesByID.removeAll()
    switch serverController.loadAllServers() {
    case .empty:
      savedServers = []
      activeServerID = nil
      transferScope = nil
      storeLoadError = nil
      fleetCoordinator.deactivate()
      syncTransferBrowserServer()
    case .loaded(let snapshot):
      // A confirmation may keep the inspector open even after fleet selection changes.
      if let id = inspectedTask?.serverID {
        let previous = savedServers.first { $0.id == id }
        let current = snapshot.servers.first { $0.id == id }
        if current == nil || current != previous
          || current?.profile.fleetConnectionToken != previous?.profile.fleetConnectionToken
        {
          resetInspector()
        }
      }
      savedServers = snapshot.servers
      activeServerID = snapshot.activeServerID
      storeLoadError = nil
      if environment.sharedExtensionStateMirror.isEnabled {
        environment.store.migrateStoredCredentialsToSharedAccessGroupIfNeeded(
          for: snapshot.servers.filter(\.hasStoredPassword).map(\.id)
        )
      }
      if transferScope == .combined && hasProAccess {
        transferBrowser.configureServer(nil)
        transferBrowser.setSceneActivity(.inactive)
        fleetCoordinator.updateServers(snapshot.servers)
        syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
      } else {
        transferScope = snapshot.activeServerID.map(MobileTransferScope.singleServer)
        fleetCoordinator.deactivate()
        syncTransferBrowserServer()
      }
    case .corruptStore(let detail):
      savedServers = []
      activeServerID = nil
      transferScope = nil
      storeLoadError = detail
      fleetCoordinator.deactivate()
      syncTransferBrowserServer()
    }
    syncSharedExtensionState()
    syncAskScope()
  }

  /// Re-evaluates `PurePTCore` localization and tracker error dictionary lookup.
  func refreshResourceStatus() {
    resourceStatus = environment.resourceChecker()
  }

  private func isSuperseded(_ summary: ServerConnectionTestSummary, for id: UUID) -> Bool {
    guard summary.ptSafeAssessment.isVerified, let invalidated = fleetSafetyInvalidations[id]
    else { return false }
    return (summary.ptSafeAssessment.checkedAt ?? .distantPast) <= invalidated
  }

  /// Tests connectivity against the currently active server profile.
  func testSavedServerConnection() async {
    guard let id = savedServer?.id else { return }
    await testServerConnection(id: id)
  }

  /// Tests connectivity against a specific saved server profile.
  func testServerConnection(id: UUID) async {
    if savedServers.first(where: { $0.id == id })?.credentialLoadWarning != nil {
      reloadSavedServer()
      if let warning = savedServers.first(where: { $0.id == id })?.credentialLoadWarning {
        lastActionError = warning
        return
      }
      lastActionError = nil
    }
    guard let current = savedServers.first(where: { $0.id == id }) else { return }
    let token = UUID()
    serverTestTokens[id] = token
    let isActiveServer = (id == savedServer?.id)
    let safetyGeneration = isActiveServer ? advancePTSafeGeneration() : ptSafeGeneration
    serverTestStatesByID[id] = .testing

    let result = await serverController.testConnection(
      profile: current.profile,
      usedStubBackend: usesStubBackend
    )
    guard serverTestTokens[id] == token,
      savedServers.contains(where: { $0.id == id })
    else {
      return
    }
    switch result {
    case .success(let summary):
      guard !isSuperseded(summary, for: id),
        !isActiveServer || safetyGeneration == ptSafeGeneration
      else {
        serverTestStatesByID[id] = .idle
        return
      }
      serverTestStatesByID[id] = .succeeded(summary)
      guard isActiveServer else { return }
      lastSessionConfig = nil
      ptSafeAssessment = summary.ptSafeAssessment
      lastErrorCategory = .none
    case .failure(let diagnosis):
      serverTestStatesByID[id] = .failed(diagnosis)
      guard isActiveServer, safetyGeneration == ptSafeGeneration else { return }
      lastSessionConfig = nil
      lastErrorCategory = DiagnosticErrorCategory.classify(errorMessage: diagnosis.detail)
      ptSafeAssessment = PTSafeModeEvaluator.evaluate(
        session: nil,
        capabilities: current.profile.capabilities,
        engine: current.profile.engine,
        policyEnabled: ptSafeModeEnabled,
        unavailableReason: .disconnected(message: diagnosis.message)
      )
    }
  }

  private func editorProfile(
    matching expected: ServerProfile?, recoverPassword: Bool
  ) throws(SingleServerSaveError) -> ServerProfile? {
    let changed = SingleServerSaveError.persistenceFailed(
      L10n.string("The server configuration changed while testing. Please try again."))
    guard let expected else { return nil }
    guard let saved = savedServers.first(where: { $0.id == expected.id }),
      saved.profile == expected
    else { throw changed }
    guard recoverPassword, let warning = saved.credentialLoadWarning else {
      return expected
    }
    // A previously unreadable password may now belong to a different endpoint under the same ID.
    let current: ServerProfile
    do {
      current = try environment.store.resolveProfile(id: expected.id)
    } catch {
      throw .persistenceFailed(warning)
    }
    var updated = expected
    updated.password = current.password
    guard updated == current else { throw changed }
    return current
  }

  /// Validates and tests a server draft without mutating persisted metadata or Keychain.
  func testDraftConnection(
    _ draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile?
  ) async -> Result<ServerConnectionTestSummary, SingleServerSaveError> {
    if mode == .add && !savedServers.isEmpty && !hasProAccess {
      return .failure(.proRequired)
    }
    let snapshot: ServerProfile?
    do {
      snapshot = try editorProfile(
        matching: expectedProfile, recoverPassword: draft.credentialMode == .keepExisting)
    } catch {
      return .failure(error)
    }
    return await serverController.testConnection(
      draft: draft,
      mode: mode,
      existingProfile: snapshot,
      usedStubBackend: usesStubBackend
    )
  }

  /// Saves a new, edited, or replacement server while preserving other profiles on failure.
  func saveServer(
    draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile? = nil,
    verifyConnection: Bool = true
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let targetExpected: ServerProfile?
    switch mode {
    case .add:
      targetExpected = nil
    case .edit, .replace:
      targetExpected = expectedProfile ?? savedServer?.profile
    }
    let expected: ServerProfile?
    do {
      expected = try editorProfile(matching: targetExpected, recoverPassword: true)
    } catch {
      return .failure(error)
    }
    let snapshotBefore = savedServers
    let initialScope = scopeGeneration
    let safetyGeneration = ptSafeGeneration
    let result = await serverController.saveServer(
      draft: draft,
      mode: mode,
      existingProfile: expected,
      verifyConnection: verifyConnection,
      usedStubBackend: usesStubBackend,
      allowMultipleProfiles: hasProAccess,
      selectAddedProfile: scopeGeneration == initialScope
    )
    if case .success(let savedResult) = result {
      guard savedServers == snapshotBefore else {
        reloadSavedServer()
        return result
      }
      storeLoadError = nil
      lastActionError = nil
      let newState = savedResult.state
      var updatedList = savedServers
      let affectedActive: Bool
      switch mode {
      case .add:
        updatedList.append(newState)
        affectedActive = savedServers.isEmpty || scopeGeneration == initialScope
        if affectedActive {
          activeServerID = newState.id
          if transferScope != .combined {
            transferScope = .singleServer(newState.id)
          }
        }
      case .edit(let id), .replace(let id):
        if let index = updatedList.firstIndex(where: { $0.id == id }) {
          updatedList[index] = newState
        } else {
          updatedList.append(newState)
        }
        serverTestStatesByID.removeValue(forKey: id)
        if activeServerID == id || updatedList.count == 1 {
          activeServerID = newState.id
          affectedActive = true
          if transferScope == .singleServer(id) {
            transferScope = .singleServer(newState.id)
          }
        } else {
          affectedActive = false
        }
      }
      if !hasProAccess, case .replace(let id) = mode, freeServerID == id {
        freeServerID = newState.id
      }
      savedServers = updatedList
      serverTestTokens.removeValue(forKey: newState.id)

      let currentSummary = savedResult.summary.flatMap { summary in
        safetyGeneration == ptSafeGeneration && !isSuperseded(summary, for: newState.id)
          ? summary : nil
      }
      if let summary = currentSummary {
        serverTestStatesByID[newState.id] = .succeeded(summary)
        if affectedActive {
          _ = advancePTSafeGeneration()
          lastSessionConfig = nil
          ptSafeAssessment = summary.ptSafeAssessment
          lastErrorCategory = .none
        }
      } else {
        serverTestStatesByID[newState.id] = .idle
      }

      if isCombinedViewActive {
        if affectedActive && currentSummary == nil {
          syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
        }
        switch mode {
        case .edit(let id), .replace(let id):
          if inspectedTask?.serverID == id {
            resetInspector()
          }
        case .add:
          break
        }
        fleetCoordinator.updateServers(updatedList)
        Task { @MainActor [weak self] in
          await self?.fleetCoordinator.refreshServer(id: newState.id, forceSessionFetch: true)
        }
      } else if affectedActive {
        syncTransferBrowserServer(resetPTSafeToUnchecked: currentSummary == nil)
      }
      if environment.sharedExtensionStateMirror.isEnabled && newState.hasStoredPassword {
        environment.store.migrateStoredCredentialsToSharedAccessGroupIfNeeded(
          for: [newState.id]
        )
      }
      syncSharedExtensionState()
      syncAskScope()
    }
    return result
  }

  /// Removes only the specified server profile and its associated Keychain credential.
  @discardableResult
  func removeSavedServer(confirmedID: UUID, expectedActiveID: UUID? = nil) -> Bool {
    guard expectedActiveID == nil || expectedActiveID == activeServerID,
      let current = savedServers.first(where: { $0.id == confirmedID })
    else {
      lastActionError = L10n.string("Server Changed")
      return false
    }
    do {
      try serverController.removeServer(id: current.profile.id)
      serverTestTokens.removeValue(forKey: current.id)
      serverTestStatesByID.removeValue(forKey: current.id)
      savedServers.removeAll { $0.id == current.id }
      storeLoadError = nil
      lastActionError = nil
      if inspectedTask?.serverID == current.id {
        resetInspector()
      }
      let removedActiveServer = activeServerID == current.id
      if removedActiveServer {
        freeServerID = nil
        activeServerID = savedServers.first?.id
        if let nextID = activeServerID {
          try? serverController.selectActiveServer(id: nextID)
        }
      }
      if savedServers.isEmpty {
        transferScope = nil
        fleetCoordinator.deactivate()
        syncTransferBrowserServer()
      } else if isCombinedViewActive {
        if removedActiveServer {
          syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
        }
        fleetCoordinator.updateServers(savedServers)
      } else if removedActiveServer {
        transferScope = activeServerID.map(MobileTransferScope.singleServer)
        syncTransferBrowserServer()
      }
      syncSharedExtensionState()
      syncAskScope()
      return true
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      lastActionError = ServerConnectionErrorClassifier.redact(
        rawDetail,
        secrets: [current.profile.password]
      )
      return false
    }
  }

  /// Surfaces a redacted action error alert message.
  func reportActionError(_ message: String) {
    lastActionError = SensitiveTextRedactor.redactSensitiveText(message)
  }

  /// Clears any transient action error alert message.
  func clearLastActionError() {
    lastActionError = nil
  }

  /// Handles read-only links opened by the user from Shortcuts or Siri.
  @discardableResult
  func handleIncomingURL(
    _ url: URL, navigation: MobileShellNavigationState, owner: InspectorOwner
  ) -> MobileShellSection? {
    guard case .success(let action) = PurePTURLRouter.parse(url) else {
      return nil
    }
    switch action {
    case .openErrors:
      if !taskController.isCommandPending {
        dismissInspector(owner: owner)
      }
      if navigation.columnVisibility == .detailOnly {
        navigation.columnVisibility = .all
      }
      if isCombinedViewActive {
        guard !taskController.isCommandPending, let activeID = savedServer?.id else {
          return .transfers
        }
        _ = switchToServer(id: activeID)
      }
      transferBrowser.setSearchQuery("")
      let wasAlreadyOnErrors = transferBrowser.activeFilter == .errors
      transferBrowser.setFilter(.errors)
      if let saved = savedServer, saved.credentialLoadWarning == nil,
        wasAlreadyOnErrors || !transferBrowser.isAwaitingErrorInspectionRefresh
      {
        Task {
          await transferBrowser.refreshNow(
            forceFullSync: true,
            coalescePendingErrorInspection: true
          )
        }
      }
      return .transfers
    case .openMainWindow, .openStatus:
      return .transfers
    case .openCreateTorrent, .openAddTorrent:
      return nil
    }
  }

  /// Executes a connectivity probe against the injected backend factory.
  func runBackendProbe(profile: ServerProfile? = nil) async {
    let targetProfile = profile ?? StubTorrentBackend.defaultProfile
    let backend = environment.backendFactory(targetProfile)
    await executeProbe(
      using: backend,
      profile: targetProfile,
      usedStubBackend: usesStubBackend || backend is StubTorrentBackend
    )
  }

  /// Probes the injected stub or uses an offline fixture in live mode.
  func runStubVerificationProbe() async {
    let backend: any TorrentBackend =
      usesStubBackend
      ? environment.backendFactory(StubTorrentBackend.defaultProfile)
      : StubTorrentBackend()
    await executeProbe(using: backend, profile: backend.currentProfile, usedStubBackend: true)
  }

  private func executeProbe(
    using backend: any TorrentBackend,
    profile: ServerProfile,
    usedStubBackend: Bool
  ) async {
    probeState = .probing
    do {
      async let sessionTask = backend.getSession()
      async let statsTask = backend.getSessionStats()
      let (session, stats) = try await (sessionTask, statsTask)
      let isPTSafe = session.isPTSafe
      let summary = BackendProbeSummary(
        serverName: profile.name,
        engineName: profile.engine.displayName,
        daemonVersion: session.version.isEmpty ? L10n.string("Unknown") : session.version,
        isPTSafe: isPTSafe,
        activeTorrentCount: stats.activeTorrentCount,
        usedStubBackend: usedStubBackend
      )
      probeState = .succeeded(summary)
    } catch {
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      probeState = .failed(SensitiveTextRedactor.redactSensitiveText(rawMessage))
    }
  }
}
