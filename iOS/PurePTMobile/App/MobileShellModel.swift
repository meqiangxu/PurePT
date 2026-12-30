import Foundation
import Observation
import PurePTCore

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

/// Lifecycle state for testing connectivity against the configured server profile.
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
  let taskController: RemoteTaskController
  let proEntitlement: MobileProEntitlementController
  // Each WindowGroup scene keeps its token alive for the lifetime of its shell.
  final class InspectorOwner {}
  private(set) weak var inspectorOwner: InspectorOwner?
  private(set) var inspectedTorrentID: TorrentID?

  private(set) var appearanceMode: MobileAppearanceMode
  private(set) var languageMode: AppLanguageMode
  private(set) var ptSafeModeEnabled: Bool
  private(set) var hitAndRunPolicy: HitAndRunPolicy
  private(set) var ptSafeAssessment: PTSafeModeAssessment
  private(set) var isCheckingPTSafeMode: Bool = false
  private(set) var isEnforcingPTSafeMode: Bool = false
  private(set) var lastSessionConfig: SessionConfig?

  private(set) var resourceStatus: MobileCoreResourceStatus
  private(set) var probeState: BackendProbeState = .idle
  private(set) var isPaywallPresented: Bool = false
  private(set) var paywallTriggerFeature: MobileProFeature?

  private var importServerGeneration: UInt64 = 0
  private var freeServerID: UUID?
  private(set) var savedProfiles: [SavedServerState] = []
  private(set) var savedServer: SavedServerState? {
    didSet {
      if oldValue != savedServer { importServerGeneration &+= 1 }
    }
  }
  private(set) var storeLoadError: String?
  private(set) var serverTestState: MobileServerTestState = .idle
  private(set) var lastActionError: String?

  private let environment: MobileAppEnvironment
  private let serverController: SingleServerProfileController
  private let enableAutomaticEntitlementRefresh: Bool
  private var needsInitialServerLoad = true
  private var serverTestGeneration: UInt64 = 0
  private var ptSafeGeneration: UInt64 = 0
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
    self.taskController = RemoteTaskController()
    self.proEntitlement = MobileProEntitlementController(
      store: environment.store,
      storeClient: environment.proStoreClient,
      sharedMirror: environment.sharedEntitlementMirror
    )
    self.appVersion = Self.resolveAppVersion()
    self.operatingSystemName = CorePlatformAdapter.operatingSystemName
    self.usesStubBackend = environment.usesStubBackendByDefault
    self.resourceStatus = environment.resourceChecker()
    self.proEntitlement.onEntitlementStatusChange = { [weak self] status in
      guard case .pro = status, let self else { return }
      self.freeServerID = nil
      self.environment.store.mobileFreeProfileID = nil
    }
    self.taskController.safetyGuardProvider = { [weak self] in
      self?.makeSafetyGuard() ?? MobileSafetyGuard()
    }
    self.taskController.onAfterMutation = { [weak self] in
      await self?.transferBrowser.refreshNow(forceFullSync: true)
    }
    transferBrowser.onSessionChange = { [weak self] in
      self?.syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
    }
    transferBrowser.onRefreshFailure = { [weak self] in
      self?.syncPTSafeAssessmentForCurrentServer(
        resetToUnchecked: true, preserveSessionRequest: true)
    }
    // A background App Intent launch must not recover journals or migrate credentials.
    if !deferServerLoadUntilActive { reloadSavedServer() }
  }

  /// Forwards app foreground/background transitions to the remote transfer browser.
  func handleSceneActivity(_ activity: TransferSceneActivity) {
    if activity == .active && needsInitialServerLoad { reloadSavedServer() }
    if activity == .background {
      syncPTSafeAssessmentForCurrentServer(resetToUnchecked: true)
    }
    if activity == .active && enableAutomaticEntitlementRefresh {
      Task {
        await proEntitlement.refreshEntitlements()
      }
    }
    transferBrowser.setSceneActivity(activity)
  }

  /// True when Mobile Pro is unlocked by a verified StoreKit 2 transaction.
  var isProUnlocked: Bool {
    proEntitlement.isProUnlocked
  }

  /// True when multiple saved profiles exist on Free or revoked Pro and the user can pick one.
  var needsFreeServerSelection: Bool {
    !isProUnlocked && savedProfiles.count > 1 && freeServerID == nil
  }

  /// Starts StoreKit transaction monitoring, loads localized product pricing, and checks status.
  func startProEntitlementMonitoring() async {
    proEntitlement.startObservingTransactions()
    async let productLoad: Void = proEntitlement.loadProduct()
    async let statusCheck: Void = proEntitlement.refreshEntitlements()
    _ = await (productLoad, statusCheck)
  }

  /// Opens the Mobile Pro upgrade sheet, optionally highlighting the triggering feature.
  func presentProUpgrade(for feature: MobileProFeature? = nil) {
    paywallTriggerFeature = feature
    isPaywallPresented = true
  }

  /// Dismisses the Mobile Pro upgrade sheet.
  func dismissProUpgrade() {
    isPaywallPresented = false
    paywallTriggerFeature = nil
  }

  /// Checks whether `feature` is unlocked, opening the upgrade sheet when locked.
  @discardableResult
  func requestProFeature(_ feature: MobileProFeature) -> Bool {
    if proEntitlement.snapshot.hasAccess(to: feature) {
      return true
    }
    presentProUpgrade(for: feature)
    return false
  }

  /// Returns whether `owner` may currently open or switch the inspected transfer.
  func canInspectTask(for owner: InspectorOwner) -> Bool {
    (inspectorOwner == nil || inspectorOwner === owner) && !taskController.isCommandPending
  }

  /// Opens the single-task inspector for `torrentID` on the currently saved server.
  func inspectTask(torrentID: TorrentID, owner: InspectorOwner) -> Bool {
    guard canInspectTask(for: owner),
      let saved = savedServer, saved.credentialLoadWarning == nil,
      let initialTorrent = transferBrowser.torrent(for: torrentID)
    else { return false }
    if inspectorOwner === owner && inspectedTorrentID == torrentID
      && taskController.detail?.id == torrentID
    {
      return true
    }
    inspectorOwner = owner
    inspectedTorrentID = torrentID
    transferBrowser.selectTorrent(torrentID)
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

  /// Polling can clear selection while the removal sheet owns the presentation.
  func shouldCloseAfterRemovalSheet(for owner: InspectorOwner, taskID: TorrentID) -> Bool {
    guard inspectorOwner === owner, inspectedTorrentID == taskID,
      taskController.removalConfirmation == nil
    else { return false }
    return taskController.didRemoveInspectedTask || transferBrowser.selectedTorrentID == nil
  }

  private func resetInspector() {
    taskController.close()
    inspectorOwner = nil
    inspectedTorrentID = nil
    transferBrowser.selectTorrent(nil)
  }

  /// Persists the preferred appearance mode for all scenes and sheets.
  func setAppearanceMode(_ mode: MobileAppearanceMode) {
    guard appearanceMode != mode else { return }
    appearanceMode = mode
    environment.store.setAppearanceModeRawValue(mode.rawValue)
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
  }

  private func applyLocalizedRefresh() {
    resourceStatus = environment.resourceChecker()
    transferBrowser.refreshLocalization()
    taskController.refreshLocalization()
    proEntitlement.refreshLocalization()
    if case .failed(let previous) = serverTestState, let profile = savedServer?.profile {
      let localized = ServerConnectionErrorClassifier.relocalized(previous, for: profile)
      serverTestState = .failed(localized)
      // A newer safety check may already have superseded the failed connection test.
      if ptSafeAssessment.state == .unavailable(.disconnected(message: previous.message)) {
        ptSafeAssessment = PTSafeModeEvaluator.evaluate(
          session: nil,
          capabilities: profile.capabilities,
          engine: profile.engine,
          policyEnabled: ptSafeModeEnabled,
          unavailableReason: .disconnected(message: localized.message)
        )
      }
    }
  }

  /// Builds a purchase-state-independent `MobileSafetyGuard` from the current local policies.
  func makeSafetyGuard(purchaseState: MobilePurchaseState? = nil) -> MobileSafetyGuard {
    MobileSafetyGuard(
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      purchaseState: purchaseState ?? proEntitlement.snapshot.purchaseState
    )
  }

  /// Builds a reusable import coordinator backed by the active environment and local policies.
  func makeImportCoordinator(
    entryPoint: SafetyEntryPoint = .manualImport
  ) -> MobileTorrentImportCoordinator {
    let generation = importServerGeneration
    return MobileTorrentImportCoordinator(
      backendFactory: environment.backendFactory,
      safetyGuardProvider: { [weak self] in
        self?.makeSafetyGuard() ?? MobileSafetyGuard()
      },
      entryPoint: entryPoint,
      profileIsCurrent: { [weak self] profile in
        guard let self, generation == self.importServerGeneration,
          let saved = self.savedServer, saved.credentialLoadWarning == nil
        else { return false }
        return saved.profile == profile
      }
    )
  }

  /// Builds a credential-free cross-process server summary for shared surfaces.
  func makeCrossProcessServerSummary() -> RedactedCrossProcessServerSummary? {
    guard let saved = savedServer else { return nil }
    return RedactedCrossProcessServerSummary.from(
      profile: saved.profile,
      ptSafeAssessment: ptSafeAssessment
    )
  }

  /// Returns allowlisted, redacted diagnostics suitable for display and bug reports.
  var sanitizedDiagnostics: SanitizedDiagnostics {
    let buildNumber =
      (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
    let profile = savedServer?.profile
    let profileKind: DaemonProfileKind = profile?.isLocal == true ? .local : .remote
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
      viewModeLabel: "Mobile List",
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
  }

  /// Persists an updated local H&R policy and syncs row evaluations and filters immediately.
  @discardableResult
  func updateHitAndRunPolicy(_ policy: HitAndRunPolicy) -> Bool {
    do {
      try environment.store.saveHitAndRunPolicy(policy)
      hitAndRunPolicy = policy
      transferBrowser.updateHitAndRunPolicy(policy)
      taskController.refreshPolicyPresentation()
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

  /// Checks and optionally enforces PT Safe Mode against the currently saved server backend.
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
  }

  /// Reloads all persisted server profiles and the active Keychain credential status.
  func reloadSavedServer() {
    needsInitialServerLoad = false
    serverTestGeneration &+= 1
    serverTestState = .idle
    switch serverController.loadAllSavedServers() {
    case .empty:
      savedProfiles = []
      savedServer = nil
      storeLoadError = nil
    case .loaded(let active, let allProfiles):
      savedProfiles = allProfiles
      savedServer = active
      storeLoadError = nil
    case .corruptStore(let detail):
      savedProfiles = []
      savedServer = nil
      storeLoadError = detail
    }
    let choice = environment.store.mobileFreeProfileID
    freeServerID = !isProUnlocked && choice == savedServer?.profile.id ? choice : nil
    syncTransferBrowserServer()
  }

  /// Allows unlimited Pro switching or one Free choice from preserved profiles.
  @discardableResult
  func selectSavedServer(id: UUID) -> Bool {
    guard savedProfiles.contains(where: { $0.profile.id == id }) else {
      return false
    }
    do {
      guard isProUnlocked || needsFreeServerSelection else {
        if id == savedServer?.profile.id { return true }
        presentProUpgrade(for: .multipleServers)
        return false
      }
      let selected = try serverController.selectActiveServer(id: id)
      if !isProUnlocked {
        freeServerID = id
        environment.store.mobileFreeProfileID = id
      }
      serverTestGeneration &+= 1
      serverTestState = .idle
      savedServer = selected
      storeLoadError = nil
      lastActionError = nil
      if let index = savedProfiles.firstIndex(where: { $0.profile.id == selected.profile.id }) {
        savedProfiles[index] = selected
      }
      syncTransferBrowserServer()
      return true
    } catch {
      lastActionError = SafetyRedactor.redactError(error)
      return false
    }
  }

  /// Re-evaluates `PurePTCore` localization and tracker error dictionary lookup.
  func refreshResourceStatus() {
    resourceStatus = environment.resourceChecker()
  }

  /// Tests connectivity against the currently saved server profile.
  func testSavedServerConnection() async {
    if savedServer?.credentialLoadWarning != nil {
      reloadSavedServer()
      if let warning = savedServer?.credentialLoadWarning {
        lastActionError = warning
        return
      }
      lastActionError = nil
    }
    guard let current = savedServer else { return }
    serverTestGeneration &+= 1
    let generation = serverTestGeneration
    let safetyGeneration = advancePTSafeGeneration()
    let targetID = current.profile.id
    serverTestState = .testing
    let result = await serverController.testConnection(
      profile: current.profile,
      usedStubBackend: usesStubBackend
    )
    guard generation == serverTestGeneration, savedServer?.profile.id == targetID else {
      return
    }
    switch result {
    case .success(let summary):
      serverTestState = .succeeded(summary)
      guard safetyGeneration == ptSafeGeneration else { return }
      lastSessionConfig = nil
      ptSafeAssessment = summary.ptSafeAssessment
      lastErrorCategory = .none
    case .failure(let diagnosis):
      serverTestState = .failed(diagnosis)
      guard safetyGeneration == ptSafeGeneration else { return }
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
    guard expected == savedServer?.profile else { throw changed }
    guard recoverPassword, let warning = savedServer?.credentialLoadWarning, var expected else {
      return expected
    }
    // A previously unreadable password may now belong to a different endpoint under the same ID.
    let current: ServerProfile
    do {
      current = try environment.store.resolveProfile(id: expected.id)
    } catch {
      throw .persistenceFailed(warning)
    }
    expected.password = current.password
    guard expected == current else { throw changed }
    return current
  }

  /// Validates and tests a server draft without mutating persisted metadata or Keychain.
  func testDraftConnection(
    _ draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile?
  ) async -> Result<ServerConnectionTestSummary, SingleServerSaveError> {
    // A new draft has its own credentials even when another profile is active.
    if mode == .add && expectedProfile == nil {
      return await serverController.testConnection(
        draft: draft, mode: .add, existingProfile: nil, usedStubBackend: usesStubBackend)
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

  /// Saves a new, edited, or replacement server while preserving the working profile on failure.
  func saveServer(
    draft: ServerEndpointDraft,
    mode: SingleServerSaveMode,
    expectedProfile: ServerProfile? = nil,
    verifyConnection: Bool = true
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let snapshot = savedServer?.profile
    let expected: ServerProfile?
    do {
      expected = try editorProfile(matching: expectedProfile ?? snapshot, recoverPassword: true)
    } catch {
      return .failure(error)
    }
    let safetyGeneration = ptSafeGeneration
    let result = await serverController.saveServer(
      draft: draft,
      mode: mode,
      existingProfile: expected,
      verifyConnection: verifyConnection,
      usedStubBackend: usesStubBackend
    )
    if case .success(let savedResult) = result {
      guard savedServer?.profile == snapshot else {
        reloadSavedServer()
        return result
      }
      serverTestGeneration &+= 1
      savedServer = savedResult.state
      if let index = savedProfiles.firstIndex(where: {
        $0.profile.id == savedResult.state.profile.id
      }) {
        savedProfiles[index] = savedResult.state
      } else if case .replace(let replacedID) = mode {
        savedProfiles.removeAll { $0.profile.id == replacedID }
        savedProfiles.append(savedResult.state)
      } else {
        savedProfiles.append(savedResult.state)
      }
      storeLoadError = nil
      lastActionError = nil
      // Persist a successful save even if backgrounding invalidated its safety check.
      if let summary = savedResult.summary, safetyGeneration == ptSafeGeneration {
        _ = advancePTSafeGeneration()
        lastSessionConfig = nil
        serverTestState = .succeeded(summary)
        ptSafeAssessment = summary.ptSafeAssessment
        lastErrorCategory = .none
        syncTransferBrowserServer(resetPTSafeToUnchecked: false)
      } else {
        serverTestState = .idle
        syncTransferBrowserServer(resetPTSafeToUnchecked: true)
      }
    }
    return result
  }

  /// Appends an additional server profile when Mobile Pro is unlocked.
  func saveAdditionalServer(
    draft: ServerEndpointDraft,
    verifyConnection: Bool = true
  ) async -> Result<SavedServerResult, SingleServerSaveError> {
    let proRequiredError = SingleServerSaveError.persistenceFailed(
      L10n.string(
        "Saving multiple servers requires PurePT Mobile Pro. Existing profiles are preserved."
      )
    )
    guard isProUnlocked else {
      presentProUpgrade(for: .multipleServers)
      return .failure(proRequiredError)
    }
    let safetyGeneration = ptSafeGeneration
    let verifiedSummary: ServerConnectionTestSummary?
    if verifyConnection {
      switch await serverController.testConnection(
        draft: draft,
        mode: .add,
        existingProfile: nil,
        usedStubBackend: usesStubBackend
      ) {
      case .success(let summary):
        verifiedSummary = summary
      case .failure(let error):
        return .failure(error)
      }
    } else {
      verifiedSummary = nil
    }
    // Re-check entitlement after async verification so a mid-flight revocation never appends.
    guard isProUnlocked else {
      presentProUpgrade(for: .multipleServers)
      return .failure(proRequiredError)
    }
    let result = await serverController.saveAdditionalServer(
      draft: draft,
      verifyConnection: false,
      usedStubBackend: usesStubBackend
    )
    if case .success(let savedResult) = result {
      serverTestGeneration &+= 1
      savedProfiles.append(savedResult.state)
      savedServer = savedResult.state
      storeLoadError = nil
      lastActionError = nil
      if let summary = verifiedSummary, safetyGeneration == ptSafeGeneration {
        _ = advancePTSafeGeneration()
        lastSessionConfig = nil
        serverTestState = .succeeded(summary)
        ptSafeAssessment = summary.ptSafeAssessment
        lastErrorCategory = .none
        syncTransferBrowserServer(resetPTSafeToUnchecked: false)
      } else {
        serverTestState = .idle
        syncTransferBrowserServer(resetPTSafeToUnchecked: true)
      }
      return .success(SavedServerResult(state: savedResult.state, summary: verifiedSummary))
    }
    return result
  }

  /// Removes a saved server profile and only its associated Keychain credentials.
  @discardableResult
  func removeSavedServer(confirmedID: UUID) -> Bool {
    guard let current = savedServer, current.profile.id == confirmedID else {
      lastActionError = L10n.string("Server Changed")
      return false
    }
    do {
      try serverController.removeServer(id: current.profile.id)
      reloadSavedServer()
      lastActionError = nil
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
      transferBrowser.setSearchQuery("")
      transferBrowser.setFilter(.errors)
      if let saved = savedServer, saved.credentialLoadWarning == nil {
        Task {
          await transferBrowser.refreshNow(forceFullSync: true)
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
