import Foundation
import Observation

private final class ShareTempFilesBox: @unchecked Sendable {
  private let lock = NSLock()
  private var urls: [URL] = []

  func replace(with newURLs: [URL]) {
    let stale = lock.withLock { () -> [URL] in
      let old = urls.filter { !newURLs.contains($0) }
      urls = newURLs
      return old
    }
    MobileImportTempFileCleaner.removeTemporaryFiles(stale)
  }

  func cleanupAll() {
    let removed = lock.withLock { () -> [URL] in
      let snapshot = urls
      urls.removeAll()
      return snapshot
    }
    MobileImportTempFileCleaner.removeTemporaryFiles(removed)
  }

  deinit {
    cleanupAll()
  }
}

/// Observable coordinator orchestrating entitlement checks, input parsing, server selection,
/// and redacted confirmation for the iOS/iPadOS Share Extension.
@MainActor
@Observable
public final class MobileShareExtensionCoordinator {
  /// Setup errors surfaced before an import preview can be prepared.
  public enum ConfigurationError: LocalizedError, Equatable, Sendable {
    /// App Group container is inaccessible (for example an unprovisioned build).
    case sharedContainerUnavailable
    /// Host app reported that its saved server store is corrupt or unreadable.
    case hostStoreUnavailable
    /// No servers have been saved in PurePT yet.
    case noServersConfigured
    /// The selected destination disappeared while the share sheet was open.
    case selectedServerUnavailable
    /// Saved server metadata exists, but Keychain credentials could not be read.
    case credentialsUnavailable(String)

    /// Localized, redacted description explaining how to recover in PurePT.
    public var errorDescription: String? {
      switch self {
      case .sharedContainerUnavailable:
        return L10n.string(
          "Shared storage between PurePT and the Share Extension is unavailable. Open PurePT to "
            + "import manually."
        )
      case .hostStoreUnavailable:
        return L10n.string(
          "PurePT could not read saved server profiles. Open PurePT to review server settings "
            + "before sharing."
        )
      case .noServersConfigured:
        return L10n.string(
          "Add a Transmission or qBittorrent server in PurePT before using the Share Extension."
        )
      case .selectedServerUnavailable:
        return L10n.string(
          "The selected server configuration is unavailable. Open PurePT to review it.")
      case .credentialsUnavailable(let detail):
        let safe = SafetyRedactor.redactForLog(detail)
        if safe.isEmpty {
          return L10n.string(
            "Saved server credentials could not be read from Keychain. Open PurePT to unlock or "
              + "update your server password."
          )
        }
        return L10n.format(
          "Saved server credentials could not be read from Keychain (%@). Open PurePT to unlock "
            + "or update your server password.",
          safe
        )
      }
    }
  }

  /// High-level lifecycle phase rendered by the Share Extension root view.
  public enum Phase: Equatable, Sendable {
    /// Checking Mobile Pro access, loading shared state, and extracting attachments.
    case loading
    /// Access blocked because Mobile Pro is absent, pending, revoked, or unverified.
    case proRequired(MobileShareProGateReason)
    /// Shared configuration or Keychain credentials are unavailable.
    case configurationUnavailable(ConfigurationError)
    /// Shared payload contained no valid `.torrent` file or `magnet:` URI.
    case invalidInput(MobileShareInputFailure)
    /// Validated input and server are ready for preview, edits, and confirmed submission.
    case ready
  }

  /// Current lifecycle phase of the Share Extension.
  public private(set) var phase: Phase = .loading
  /// Servers whose metadata and Keychain credentials loaded cleanly.
  public private(set) var availableServers: [SavedServerState] = []
  /// Servers skipped because their Keychain credentials could not be loaded.
  public private(set) var credentialFailedServers: [SavedServerState] = []
  /// Currently selected destination server.
  public private(set) var selectedServer: SavedServerState?
  /// Common import coordinator reused for preview, safety checks, and submission.
  public private(set) var importCoordinator: MobileTorrentImportCoordinator?
  /// UI language mode mirrored from the host app.
  public private(set) var languageMode: AppLanguageMode = .system
  /// Raw appearance mode string mirrored from the host app.
  public private(set) var appearanceModeRawValue: String?
  /// Last update timestamp recorded in the shared App Group state.
  public private(set) var sharedStateUpdatedAt: Date?
  /// True after a terminal outcome (added, duplicate, unconfirmed, or uncertain) is recorded.
  public private(set) var isCompleted: Bool = false
  /// True while a submission RPC request is actively executing.
  public private(set) var isSubmitting: Bool = false
  /// Monotonic counter incremented each time a preview preparation starts.
  public private(set) var prepareGeneration: UInt64 = 0

  private let appGroupAccessible: Bool
  private let sharedStateMirror: MobileShareExtensionSharedStateMirror
  private let entitlementMirror: MobileProEntitlementMirror
  private let proStoreClient: any MobileProStoreClient
  private let credentialStore: any CredentialStoring
  private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private let inputLoader: @Sendable () async -> MobileShareLoadBatch
  private let inputParser: MobileShareInputExtractor.TorrentParser
  private let onLanguageModeChanged: (@MainActor (AppLanguageMode) -> Void)?
  private let maxTorrentBytes: Int

  private struct SavedRetryEdits {
    let serverID: UUID
    let submissionKey: String
    let destinationDir: String?
    let isDestinationOverridden: Bool
    let startImmediately: Bool
    let fileSelection: MobileImportFileSelection?
    let selectedCategory: String?
    let isCategoryOverridden: Bool
    let selectedLabels: [String]
    let isLabelsOverridden: Bool
  }

  private let tempFilesBox = ShareTempFilesBox()
  private var reusablePrepared: MobileImportPreparedSource?
  private var pendingRetryEdits: SavedRetryEdits?
  private var serverRecords: [MobileShareServerRecord] = []
  private var ptSafeModeEnabled: Bool = true
  private var hitAndRunPolicy = HitAndRunPolicy()
  private var autoCategoryRules: [MobileAutoCategoryRule] = []
  private var currentPurchaseState: MobilePurchaseState = .free
  private var cancelLoadOperation: (() -> Void)?
  private var generation: UInt64 = 0
  private var submitInFlight = false

  /// Creates a Share Extension coordinator with injectable mirrors, Keychain, and backend.
  public convenience init(
    appGroupAccessible: Bool,
    sharedStateMirror: MobileShareExtensionSharedStateMirror,
    entitlementMirror: MobileProEntitlementMirror,
    proStoreClient: any MobileProStoreClient,
    credentialStore: any CredentialStoring,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    inputLoader: @escaping @Sendable () async -> MobileShareLoadBatch,
    onLanguageModeChanged: (@MainActor (AppLanguageMode) -> Void)? = nil,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes
  ) {
    self.init(
      appGroupAccessible: appGroupAccessible,
      sharedStateMirror: sharedStateMirror,
      entitlementMirror: entitlementMirror,
      proStoreClient: proStoreClient,
      credentialStore: credentialStore,
      backendFactory: backendFactory,
      inputLoader: inputLoader,
      onLanguageModeChanged: onLanguageModeChanged,
      maxTorrentBytes: maxTorrentBytes,
      inputParser: MobileShareInputExtractor.defaultParse
    )
  }

  init(
    appGroupAccessible: Bool,
    sharedStateMirror: MobileShareExtensionSharedStateMirror,
    entitlementMirror: MobileProEntitlementMirror,
    proStoreClient: any MobileProStoreClient,
    credentialStore: any CredentialStoring,
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend,
    inputLoader: @escaping @Sendable () async -> MobileShareLoadBatch,
    onLanguageModeChanged: (@MainActor (AppLanguageMode) -> Void)? = nil,
    maxTorrentBytes: Int = TorrentFileParser.maxTorrentFileBytes,
    inputParser: @escaping MobileShareInputExtractor.TorrentParser
  ) {
    self.appGroupAccessible = appGroupAccessible
    self.sharedStateMirror = sharedStateMirror
    self.entitlementMirror = entitlementMirror
    self.proStoreClient = proStoreClient
    self.credentialStore = credentialStore
    self.backendFactory = backendFactory
    self.inputLoader = inputLoader
    self.onLanguageModeChanged = onLanguageModeChanged
    self.maxTorrentBytes = maxTorrentBytes
    self.inputParser = inputParser
  }

  deinit {
    tempFilesBox.cleanupAll()
  }

  /// Runs entitlement verification, shared-state loading, Keychain hydration, and preview setup.
  public func load() async {
    cancelLoadOperation?()
    cancelLoadOperation = nil
    importCoordinator?.cancel()
    importCoordinator = nil
    reusablePrepared = nil
    pendingRetryEdits = nil
    availableServers = []
    credentialFailedServers = []
    selectedServer = nil
    isCompleted = false
    isSubmitting = false
    submitInFlight = false
    generation &+= 1
    let currentGen = generation
    phase = .loading

    guard appGroupAccessible, sharedStateMirror.isEnabled else {
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.sharedContainerUnavailable)
      return
    }

    guard await verifyAccess(generation: currentGen) else { return }

    guard refreshServers(preferredID: nil) else { return }
    let batch = await runTrackedLoadOperation(generation: currentGen) { [inputLoader] in
      await inputLoader()
    }
    guard let batch, currentGen == generation, !Task.isCancelled else {
      if let batch {
        Self.cleanupBatchTempFiles(batch)
      }
      return
    }

    let extracted = await runTrackedLoadOperation(generation: currentGen) {
      [maxTorrentBytes, inputParser] in
      if Task.isCancelled {
        Self.cleanupBatchTempFiles(batch)
        return nil as MobileSharePreparedExtractionResult?
      }
      return await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          let result = MobileShareInputExtractor.extractPrepared(
            from: batch,
            maxTorrentBytes: maxTorrentBytes,
            parser: inputParser
          )
          continuation.resume(returning: result)
        }
      }
    }
    let extractionResult = extracted.flatMap { $0 }
    guard let extractionResult, currentGen == generation, !Task.isCancelled else {
      if case .resolved(_, let ownedTempFiles)? = extractionResult {
        MobileImportTempFileCleaner.removeTemporaryFiles(ownedTempFiles)
      } else {
        Self.cleanupBatchTempFiles(batch)
      }
      return
    }

    switch extractionResult {
    case .unsupported(let failure):
      tempFilesBox.cleanupAll()
      phase = .invalidInput(failure)
      return
    case .resolved(let prepared, let ownedTempFiles):
      tempFilesBox.replace(with: ownedTempFiles)
      reusablePrepared = prepared
    }

    // Files may have spent minutes retrieving the attachment from iCloud.
    guard await verifyAccess(generation: currentGen) else { return }
    phase = .ready
    await prepareCurrentServer(generation: currentGen)
  }

  /// Switches the target server and re-prepares the same shared input without deleting temp files.
  public func selectServer(id: UUID) async {
    guard !isSubmitting, !submitInFlight, !isCompleted,
      let next = availableServers.first(where: { $0.id == id }),
      next.id != selectedServer?.id
    else {
      return
    }
    importCoordinator?.cancel()
    importCoordinator = nil
    pendingRetryEdits = nil
    generation &+= 1
    let currentGen = generation
    selectedServer = next
    guard await verifyAccess(generation: currentGen) else { return }
    await prepareCurrentServer(generation: currentGen)
  }

  /// Retries validation, PT Safe Mode check, and preview loading against the selected server.
  public func retryPrepare() async {
    guard !isSubmitting, !submitInFlight, !isCompleted,
      phase == .ready, let currentServerID = selectedServer?.id, let prepared = reusablePrepared
    else {
      return
    }
    let edits: SavedRetryEdits?
    if case .preview(let preview) = importCoordinator?.state {
      let captured = Self.makeSavedRetryEdits(from: preview, serverID: currentServerID)
      pendingRetryEdits = captured
      edits = captured
    } else if let pendingRetryEdits,
      pendingRetryEdits.serverID == currentServerID,
      pendingRetryEdits.submissionKey == prepared.submissionKey
    {
      edits = pendingRetryEdits
    } else {
      pendingRetryEdits = nil
      edits = nil
    }
    generation &+= 1
    let currentGen = generation
    importCoordinator?.cancel()
    importCoordinator = nil
    guard await verifyAccess(generation: currentGen),
      refreshServers(preferredID: currentServerID)
    else {
      if currentGen == generation {
        pendingRetryEdits = nil
      }
      return
    }
    await prepareCurrentServer(generation: currentGen, retryEdits: edits)
  }

  /// Submits the active preview with a strict single-flight guard against duplicate taps.
  @discardableResult
  public func submit() async -> MobileImportSubmissionOutcome? {
    guard !submitInFlight, !isCompleted,
      let coordinator = importCoordinator, case .preview(let confirmed) = coordinator.state,
      let server = selectedServer
    else {
      return nil
    }
    submitInFlight = true
    isSubmitting = true
    defer {
      submitInFlight = false
      isSubmitting = false
    }

    guard await verifyAccess(generation: generation),
      coordinator.state == .preview(confirmed)
    else { return nil }

    pendingRetryEdits = Self.makeSavedRetryEdits(from: confirmed, serverID: server.id)
    let outcome = await coordinator.submit(profile: server.profile)
    guard let outcome else { return nil }
    switch outcome {
    case .added, .duplicate, .unconfirmedUpload, .uncertainAfterConnectionLoss:
      isCompleted = true
      pendingRetryEdits = nil
      tempFilesBox.cleanupAll()
    case .cancelled:
      pendingRetryEdits = nil
    }
    return outcome
  }

  /// Cancels any active operation and deletes all owned temporary files.
  public func cancel() {
    generation &+= 1
    cancelLoadOperation?()
    cancelLoadOperation = nil
    importCoordinator?.cancel()
    importCoordinator = nil
    reusablePrepared = nil
    pendingRetryEdits = nil
    isSubmitting = false
    submitInFlight = false
    tempFilesBox.cleanupAll()
  }

  /// Idempotently cleans up owned temporary files when completing the extension request.
  public func finish() {
    cancelLoadOperation?()
    cancelLoadOperation = nil
    importCoordinator?.cleanupTrackedFiles()
    reusablePrepared = nil
    pendingRetryEdits = nil
    tempFilesBox.cleanupAll()
  }

  private func refreshServers(preferredID: UUID?) -> Bool {
    availableServers = []
    credentialFailedServers = []
    selectedServer = nil
    let sharedState: MobileShareExtensionSharedState
    switch sharedStateMirror.loadStateResult() {
    case .missing:
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.noServersConfigured)
      return false
    case .corrupt:
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.hostStoreUnavailable)
      return false
    case .loaded(let decoded):
      sharedState = decoded
    }
    serverRecords = sharedState.servers
    applySharedStateMetadata(sharedState)

    if sharedState.isHostStoreUnavailable {
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.hostStoreUnavailable)
      return false
    }
    guard !sharedState.servers.isEmpty else {
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.noServersConfigured)
      return false
    }

    var loadedServers: [SavedServerState] = []
    var failedServers: [SavedServerState] = []
    var firstCredentialError: String?

    for record in sharedState.servers {
      do {
        let password = try passwordForShare(record)
        let profile = record.toServerProfile(password: password)
        loadedServers.append(
          SavedServerState(
            profile: profile,
            hasStoredPassword: !password.isEmpty,
            redactedEndpoint: record.redactedEndpoint
          )
        )
      } catch {
        let classified = KeychainAccessFailure.classify(error)
        let warning =
          classified?.redactedMessage
          ?? SafetyRedactor.redactError(error)
        if firstCredentialError == nil {
          firstCredentialError = warning
        }
        let profile = record.toServerProfile(password: "")
        failedServers.append(
          SavedServerState(
            profile: profile,
            hasStoredPassword: true,
            credentialLoadWarning: warning,
            redactedEndpoint: record.redactedEndpoint
          )
        )
      }
    }

    availableServers = loadedServers
    credentialFailedServers = failedServers

    guard !loadedServers.isEmpty else {
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.credentialsUnavailable(firstCredentialError ?? ""))
      return false
    }

    // Preview may enforce PT settings. Never substitute another daemon for a missing target.
    let targetID = preferredID ?? sharedState.selectedServerID
    let target = loadedServers.first { $0.id == targetID }
    if targetID != nil && target == nil {
      tempFilesBox.cleanupAll()
      phase = .configurationUnavailable(.selectedServerUnavailable)
      return false
    }
    selectedServer = target ?? loadedServers[0]
    return true
  }

  private func passwordForShare(_ record: MobileShareServerRecord) throws -> String {
    let password: String
    if let keychain = credentialStore as? KeychainCredentialStore {
      let item = try keychain.shareCredential(for: record.id)
      guard item?.revision == record.credentialRevision else {
        throw KeychainCredentialStoreError.invalidData
      }
      password = item?.password ?? ""
    } else {
      password = try credentialStore.loadPassword(for: record.id) ?? ""
    }
    guard record.hasStoredPassword == !password.isEmpty else {
      throw KeychainCredentialStoreError.invalidData
    }
    return password
  }

  private func isCurrent(_ profile: ServerProfile) -> Bool {
    guard entitlementMirror.loadSnapshot()?.isVerifiedRevocation != true,
      let state = sharedStateMirror.loadState(), !state.isHostStoreUnavailable,
      state.ptSafeModeEnabled == ptSafeModeEnabled,
      let record = serverRecords.first(where: { $0.id == profile.id }),
      state.servers.first(where: { $0.id == profile.id }) == record,
      let password = try? passwordForShare(record)
    else { return false }
    return password.utf8.elementsEqual(profile.password.utf8)
  }

  // A preview can enforce daemon settings, so retries and switches also need fresh access.
  private func verifyAccess(generation currentGen: UInt64) async -> Bool {
    let liveResult: MobileProEntitlementCheckResult?
    do {
      liveResult = try await proStoreClient.currentEntitlementStatus(
        productID: MobileProProductCatalog.productID
      )
    } catch {
      liveResult = nil
    }
    guard currentGen == generation, !Task.isCancelled else { return false }
    let mirroredSnapshot = entitlementMirror.loadSnapshot()
    let decision = MobileShareExtensionEntitlementGate.evaluate(
      liveResult: liveResult,
      mirroredSnapshot: mirroredSnapshot
    )
    if let liveResult {
      syncEntitlementMirror(liveResult: liveResult, previous: mirroredSnapshot, decision: decision)
    }
    if case .blocked(let reason) = decision {
      currentPurchaseState = Self.purchaseState(for: reason)
      importCoordinator?.cancel()
      importCoordinator = nil
      reusablePrepared = nil
      pendingRetryEdits = nil
      tempFilesBox.cleanupAll()
      selectedServer = nil
      availableServers = []
      phase = .proRequired(reason)
      return false
    }
    currentPurchaseState = .pro

    return true
  }

  private func prepareCurrentServer(
    generation targetGen: UInt64,
    retryEdits: SavedRetryEdits? = nil
  ) async {
    guard let server = selectedServer, let prepared = reusablePrepared else { return }
    let matchingEdits = retryEdits.flatMap { $0.serverID == server.id ? $0 : nil }
    var initialDestinationDir: String?
    var invalidDestinationToRestore: String?
    if let matchingEdits, matchingEdits.isDestinationOverridden,
      let rawDir = matchingEdits.destinationDir
    {
      do {
        initialDestinationDir = try MobileTorrentImporter.validateDestinationDir(rawDir)
      } catch {
        invalidDestinationToRestore = rawDir
      }
    }
    prepareGeneration &+= 1
    let pinnedID = server.id
    let coordinator = MobileTorrentImportCoordinator(
      backendFactory: backendFactory,
      safetyGuardProvider: { [weak self] in
        guard let self else {
          return MobileSafetyGuard(
            ptSafeModeEnabled: true,
            hitAndRunPolicy: HitAndRunPolicy(),
            purchaseState: .free
          )
        }
        return MobileSafetyGuard(
          ptSafeModeEnabled: self.ptSafeModeEnabled || !self.isCurrent(server.profile),
          hitAndRunPolicy: self.hitAndRunPolicy,
          purchaseState: self.currentPurchaseState
        )
      },
      entryPoint: .shareImport,
      profileIsCurrent: { [weak self] profile in
        guard let self else { return false }
        return self.generation == targetGen && self.selectedServer?.id == pinnedID
          && profile.id == pinnedID && self.isCurrent(profile)
      },
      autoCategoryRulesProvider: { [weak self] in
        self?.autoCategoryRules ?? []
      },
      enableAutoClassificationProvider: { true }
    )
    importCoordinator = coordinator
    await coordinator.prepare(
      prepared: prepared,
      profile: server.profile,
      destinationDir: initialDestinationDir,
      startImmediately: matchingEdits?.startImmediately ?? true,
      fileSelection: matchingEdits?.fileSelection
    )
    guard generation == targetGen,
      importCoordinator === coordinator,
      case .preview(let freshPreview) = coordinator.state
    else {
      return
    }
    if let matchingEdits {
      if matchingEdits.submissionKey == freshPreview.prepared.submissionKey {
        applyRetryEdits(
          matchingEdits,
          to: coordinator,
          freshPreview: freshPreview,
          profile: server.profile,
          invalidDestinationToRestore: invalidDestinationToRestore
        )
      }
      pendingRetryEdits = nil
    }
  }

  private static func makeSavedRetryEdits(
    from preview: MobileImportPreview,
    serverID: UUID
  ) -> SavedRetryEdits {
    SavedRetryEdits(
      serverID: serverID,
      submissionKey: preview.prepared.submissionKey,
      destinationDir: preview.destinationDir,
      isDestinationOverridden: preview.isDestinationOverridden,
      startImmediately: preview.startImmediately,
      fileSelection: preview.prepared.supportsFileSelection ? preview.fileSelection : nil,
      selectedCategory: preview.selectedCategory,
      isCategoryOverridden: preview.isCategoryOverridden,
      selectedLabels: preview.selectedLabels,
      isLabelsOverridden: preview.isLabelsOverridden
    )
  }

  private func applyRetryEdits(
    _ edits: SavedRetryEdits,
    to coordinator: MobileTorrentImportCoordinator,
    freshPreview: MobileImportPreview,
    profile: ServerProfile,
    invalidDestinationToRestore: String?
  ) {
    var compatibilityErrors: [MobileImportValidationError] = []

    if let invalidDestinationToRestore {
      coordinator.updateDestinationDir(invalidDestinationToRestore)
      compatibilityErrors.append(.invalidDestinationDirectory)
    } else if edits.isDestinationOverridden && edits.destinationDir == nil {
      coordinator.updateDestinationDir(nil)
    }

    if let savedSelection = edits.fileSelection,
      freshPreview.prepared.supportsFileSelection,
      let metadata = freshPreview.prepared.metadata
    {
      let supported = Set(freshPreview.supportedFilePriorities)
      var seenLevels = Set<TorrentFilePriority>()
      for file in metadata.files where !file.isPadding && savedSelection.isWanted(file.index) {
        let level = savedSelection.priority(for: file.index)
        if level != .normal && !supported.contains(level) && seenLevels.insert(level).inserted {
          compatibilityErrors.append(
            .submissionFailed(
              L10n.format(
                "%@ does not support %@ file priority.",
                profile.engine.displayName,
                level.label
              )
            )
          )
        }
      }
    }

    if edits.isCategoryOverridden {
      coordinator.updateCategory(edits.selectedCategory)
      if let category = edits.selectedCategory {
        let safeCategory = MobileTorrentImporter.displayText(
          category,
          secrets: [profile.password]
        )
        if !profile.capabilities.supportsCategories {
          compatibilityErrors.append(.unsupportedCategory(safeCategory))
        } else if freshPreview.autoClassification.categoriesLoaded,
          !freshPreview.autoClassification.availableCategories.contains(where: {
            $0.name == category
          })
        {
          compatibilityErrors.append(.unavailableCategory(safeCategory))
        }
      }
    }

    if edits.isLabelsOverridden {
      coordinator.updateLabels(edits.selectedLabels)
      if !edits.selectedLabels.isEmpty && !freshPreview.autoClassification.supportsLabels {
        compatibilityErrors.append(
          .labelsUnavailable(L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"))
        )
      }
    }

    if compatibilityErrors.count == 1 {
      coordinator.setLastError(compatibilityErrors[0])
    } else if compatibilityErrors.count > 1 {
      let combined = compatibilityErrors.compactMap(\.errorDescription).joined(separator: "\n")
      coordinator.setLastError(.submissionFailed(combined))
    }
  }

  private func applySharedStateMetadata(_ state: MobileShareExtensionSharedState) {
    ptSafeModeEnabled = state.ptSafeModeEnabled
    hitAndRunPolicy = state.hitAndRunPolicy
    autoCategoryRules = state.autoCategoryRules
    languageMode = state.languageMode
    appearanceModeRawValue = state.appearanceModeRawValue
    sharedStateUpdatedAt = state.updatedAt
    onLanguageModeChanged?(state.languageMode)
  }

  private static func purchaseState(for reason: MobileShareProGateReason) -> MobilePurchaseState {
    switch reason {
    case .revoked:
      return .revokedPro
    case .freeTier, .pendingApproval, .verificationFailed:
      return .free
    }
  }

  private func syncEntitlementMirror(
    liveResult: MobileProEntitlementCheckResult,
    previous: MobileProEntitlementSnapshot?,
    decision: MobileShareAccessDecision
  ) {
    let now = Date()
    switch liveResult {
    case .entitled(let transaction) where transaction.isActiveEntitlement:
      // A stale StoreKit result must not overwrite a refund published by the host.
      guard case .allowed = decision else { return }
      entitlementMirror.saveSnapshot(
        MobileProEntitlementSnapshot(
          productID: MobileProProductCatalog.productID,
          status: .pro(transaction.unlockRecord),
          lastVerifiedAt: now
        )
      )
    case .entitled(let transaction):
      entitlementMirror.saveSnapshot(
        MobileProEntitlementSnapshot(
          productID: MobileProProductCatalog.productID,
          status: .revoked(transaction.revocationRecord(fallbackDate: now)),
          lastVerifiedAt: now
        )
      )
    case .revoked(let revocation):
      entitlementMirror.saveSnapshot(
        MobileProEntitlementSnapshot(
          productID: MobileProProductCatalog.productID,
          status: .revoked(revocation),
          lastVerifiedAt: now
        )
      )
    case .notEntitled:
      if previous?.isPendingApproval != true {
        entitlementMirror.saveSnapshot(
          MobileProEntitlementSnapshot(
            productID: MobileProProductCatalog.productID,
            status: .free,
            lastVerifiedAt: now
          )
        )
      }
    case .verificationFailed:
      break
    }
  }

  private func runTrackedLoadOperation<T: Sendable>(
    generation targetGen: UInt64,
    _ operation: @escaping @Sendable () async -> T
  ) async -> T? {
    guard targetGen == generation, !Task.isCancelled else { return nil }
    let task = Task.detached(priority: .userInitiated) {
      await operation()
    }
    cancelLoadOperation = { task.cancel() }
    defer {
      if targetGen == generation {
        cancelLoadOperation = nil
      }
    }
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private nonisolated static func cleanupBatchTempFiles(_ batch: MobileShareLoadBatch) {
    var urls: [URL] = []
    for candidate in batch.candidates {
      switch candidate {
      case .torrentFileURL(let url, let cleanup) where cleanup:
        urls.append(url)
      case .preparedTorrent(let prepared):
        urls.append(contentsOf: prepared.temporaryFileURLs)
      default:
        break
      }
    }
    MobileImportTempFileCleaner.removeTemporaryFiles(urls)
  }
}
