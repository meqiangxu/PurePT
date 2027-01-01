import AppKit
import PurePTCore
import SwiftUI
import UniformTypeIdentifiers

struct ParsedTorrentFileBundle: Sendable {
  let metadata: TorrentFileMetadata
  let sourceSignature: WatchFolderMonitor.FileSignature?
  let selectedFileIndices: Set<Int>
  let fileSizesByIndex: [Int: Int64]
  let fileTreeNodes: [TorrentFileTreeNode]
  let expandedDirectoryIDs: Set<String>
}

enum ParsedTorrentFileLoader {
  static func load(url: URL) async throws -> ParsedTorrentFileBundle {
    try await Task.detached(priority: .userInitiated) {
      let beforeSignature = WatchFolderMonitor.statRegularFileSignature(at: url)
      let metadata = try TorrentFileParser.parse(url: url)
      let afterSignature = WatchFolderMonitor.statRegularFileSignature(at: url)
      let sourceSignature: WatchFolderMonitor.FileSignature? =
        (beforeSignature != nil && beforeSignature == afterSignature)
        ? beforeSignature
        : nil
      let selectedIndices = Set(metadata.files.map(\.index))
      let sizesByIndex = Dictionary(
        uniqueKeysWithValues: metadata.files.map { ($0.index, $0.length) }
      )
      let nodes = TorrentFileTreeBuilder.buildTree(from: metadata.files)
      let expandedIDs = TorrentFileTreeBuilder.topLevelDirectoryIDs(in: nodes)
      return ParsedTorrentFileBundle(
        metadata: metadata,
        sourceSignature: sourceSignature,
        selectedFileIndices: selectedIndices,
        fileSizesByIndex: sizesByIndex,
        fileTreeNodes: nodes,
        expandedDirectoryIDs: expandedIDs
      )
    }.value
  }
}

enum AddTorrentPTSafePolicy: Sendable {
  static func isUnpausedAddBlocked(
    ptSafeModeEnabled: Bool,
    startPaused: Bool,
    isPTSafe: Bool?
  ) -> Bool {
    ptSafeModeEnabled && !startPaused && isPTSafe != true
  }
}

enum AddTorrentSheetPolicy {
  struct DirectoryTarget: Equatable, Sendable {
    private let profileID: UUID
    private let engine: EngineKind
    private let endpoint: String

    init(_ profile: ServerProfile) {
      profileID = profile.id
      engine = profile.engine
      endpoint = profile.normalizedEndpointKey
    }
  }

  enum DownloadDirOrigin: Equatable, Sendable {
    case automatic
    case explicit(target: DirectoryTarget?, isPrefill: Bool = false)
  }

  struct DownloadDirState: Equatable, Sendable {
    var text: String = ""
    var lastAutoFilled: String = ""
    var origin: DownloadDirOrigin = .automatic

    var explicitInput: String? {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      switch origin {
      case .explicit:
        return trimmed
      case .automatic:
        return trimmed != lastAutoFilled ? trimmed : nil
      }
    }

    mutating func setAutoFilled(_ value: String) {
      text = value
      lastAutoFilled = value
      origin = .automatic
    }

    mutating func setExplicit(
      _ value: String,
      target: DirectoryTarget?,
      isPrefill: Bool = false
    ) {
      text = value
      lastAutoFilled = ""
      origin = .explicit(target: target, isPrefill: isPrefill)
    }

    mutating func setUserText(_ value: String, target: DirectoryTarget?) {
      text = value
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        origin = .automatic
      } else if case .explicit(let boundTarget, _) = origin,
        target == nil || boundTarget == target
      {
        origin = .explicit(target: boundTarget, isPrefill: false)
      } else if trimmed != lastAutoFilled {
        origin = .explicit(target: target, isPrefill: false)
      } else {
        origin = .automatic
      }
    }

    mutating func setUserSelection(_ value: String, target: DirectoryTarget?) {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        text = value
        origin = .automatic
      } else {
        setExplicit(value, target: target, isPrefill: false)
      }
    }

    mutating func clearPrefillIfNeeded(fallbackAutoFillDir: String) {
      if case .explicit(_, isPrefill: true) = origin {
        setAutoFilled(fallbackAutoFillDir)
      }
    }

    mutating func syncAutoFill(nextDir: String) {
      guard case .automatic = origin,
        AddTorrentSheetPolicy.shouldAutoUpdateDownloadDir(
          currentText: text,
          lastAutoFilledDir: lastAutoFilled
        )
      else { return }
      if text != nextDir {
        text = nextDir
      }
      if lastAutoFilled != nextDir {
        lastAutoFilled = nextDir
      }
    }

    mutating func applyTargetChange(to newTarget: DirectoryTarget, fallbackAutoFillDir: String) {
      if case .explicit(let boundTarget, let isPrefill) = origin {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, boundTarget == nil || boundTarget == newTarget {
          origin = .explicit(target: newTarget, isPrefill: isPrefill)
          return
        }
      }
      setAutoFilled(fallbackAutoFillDir)
    }
  }

  struct TargetCategoryCache: Equatable, Sendable {
    private(set) var target: ServerCategoryTarget?
    private(set) var categories: [TorrentCategory] = []
    private(set) var isLoaded: Bool = false
    private(set) var isLoading: Bool = false
    private(set) var errorMessage: String?
    private(set) var generation: UInt64 = 0

    @discardableResult
    mutating func beginLoad(for nextTarget: ServerCategoryTarget) -> UInt64 {
      generation &+= 1
      if target != nextTarget {
        target = nextTarget
        categories = []
        isLoaded = false
      }
      isLoading = true
      errorMessage = nil
      return generation
    }

    @discardableResult
    mutating func finishLoad(
      for loadedTarget: ServerCategoryTarget,
      categories nextCategories: [TorrentCategory],
      generation expectedGeneration: UInt64? = nil
    ) -> Bool {
      if let expectedGeneration {
        guard target == loadedTarget, generation == expectedGeneration else { return false }
      } else {
        guard target == loadedTarget else { return false }
      }
      generation &+= 1
      categories = nextCategories
      isLoaded = true
      isLoading = false
      errorMessage = nil
      return true
    }

    @discardableResult
    mutating func failLoad(
      for failedTarget: ServerCategoryTarget,
      message: String,
      generation expectedGeneration: UInt64? = nil
    ) -> Bool {
      if let expectedGeneration {
        guard target == failedTarget, generation == expectedGeneration else { return false }
      } else {
        guard target == failedTarget else { return false }
      }
      generation &+= 1
      categories = []
      isLoaded = false
      isLoading = false
      errorMessage = message
      return true
    }

    mutating func reset(to nextTarget: ServerCategoryTarget? = nil) {
      guard
        target != nextTarget || !categories.isEmpty || isLoaded || isLoading || errorMessage != nil
      else { return }
      generation &+= 1
      target = nextTarget
      categories = []
      isLoaded = false
      isLoading = false
      errorMessage = nil
    }

    func categories(for expectedTarget: ServerCategoryTarget) -> [TorrentCategory]? {
      guard target == expectedTarget, isLoaded else { return nil }
      return categories
    }
  }

  struct CategoryControlsState: Equatable, Sendable {
    let target: ServerCategoryTarget?
    let isVisible: Bool
    let isManagementEnabled: Bool
    let categories: [TorrentCategory]
    let categoriesMatchTarget: Bool
    let selectedCategory: String
    let autoManagedSelection: Int
    let isLoading: Bool
    let errorMessage: String?
  }

  /// Resolves category visibility, editability, list, and selection for `targetPlan`.
  static func resolveCategoryControls(
    targetPlan: ImportRoutingPlan?,
    canAddressTarget: Bool,
    selectedProfileID: UUID,
    selectedProfileCategories: [TorrentCategory],
    remoteCache: TargetCategoryCache,
    selectedCategory: String,
    selectedCategoryTarget: ServerCategoryTarget?,
    autoManagedSelection: Int
  ) -> CategoryControlsState {
    guard let targetPlan else {
      return CategoryControlsState(
        target: nil,
        isVisible: false,
        isManagementEnabled: false,
        categories: [],
        categoriesMatchTarget: false,
        selectedCategory: "",
        autoManagedSelection: 0,
        isLoading: false,
        errorMessage: nil
      )
    }
    let target = ServerCategoryTarget(targetPlan.targetServer)
    guard target.supportsCategories else {
      return CategoryControlsState(
        target: target,
        isVisible: false,
        isManagementEnabled: false,
        categories: [],
        categoriesMatchTarget: false,
        selectedCategory: "",
        autoManagedSelection: 0,
        isLoading: false,
        errorMessage: nil
      )
    }
    let isSelectedProfile = target.profileID == selectedProfileID
    let resolvedCategories: [TorrentCategory]
    let categoriesMatchTarget: Bool
    let isLoading: Bool
    let errorMessage: String?
    if !canAddressTarget {
      resolvedCategories = []
      categoriesMatchTarget = false
      isLoading = false
      errorMessage = nil
    } else if isSelectedProfile {
      resolvedCategories = selectedProfileCategories
      categoriesMatchTarget = true
      isLoading = false
      errorMessage = nil
    } else if let cached = remoteCache.categories(for: target) {
      resolvedCategories = cached
      categoriesMatchTarget = true
      isLoading = false
      errorMessage = nil
    } else {
      resolvedCategories = []
      categoriesMatchTarget = false
      isLoading = remoteCache.target == target && remoteCache.isLoading
      errorMessage = remoteCache.target == target ? remoteCache.errorMessage : nil
    }

    let boundToTarget = selectedCategoryTarget == target && canAddressTarget
    let usingPlanFallback = !boundToTarget || selectedCategory.isEmpty
    let rawCategory =
      usingPlanFallback
      ? (TorrentCategoryUtility.normalizeName(targetPlan.category) ?? "")
      : selectedCategory
    let effectiveCategory: String
    if !usingPlanFallback, categoriesMatchTarget, !rawCategory.isEmpty,
      !resolvedCategories.contains(where: { $0.name == rawCategory })
    {
      effectiveCategory = ""
    } else {
      effectiveCategory = rawCategory
    }
    let effectiveAutoManaged = boundToTarget ? autoManagedSelection : 0
    return CategoryControlsState(
      target: target,
      isVisible: true,
      isManagementEnabled: canAddressTarget,
      categories: resolvedCategories,
      categoriesMatchTarget: categoriesMatchTarget,
      selectedCategory: effectiveCategory,
      autoManagedSelection: effectiveAutoManaged,
      isLoading: isLoading,
      errorMessage: errorMessage
    )
  }

  /// Clears any browser-prefilled category override and records an explicit user selection.
  static func applyCategorySelection(
    _ newValue: String,
    target: ServerCategoryTarget,
    explicitCategoryOverride: inout String?,
    selectedCategory: inout String,
    selectedCategoryTarget: inout ServerCategoryTarget?
  ) {
    explicitCategoryOverride = nil
    selectedCategory = newValue
    selectedCategoryTarget = target
  }

  /// Identifies the source input that prompted an explicit per-import target server choice.
  enum ExplicitTargetSource: Equatable, Sendable {
    case magnetOrURL(String)
    case torrentFile(parseGeneration: Int)
  }

  /// Binds an explicit per-import target server choice to the source that prompted it.
  struct ExplicitTargetChoice: Equatable, Sendable {
    let serverID: UUID
    let source: ExplicitTargetSource
  }

  /// Normalizes the current import source for binding explicit target choices.
  ///
  /// Trims surrounding whitespace on magnet/URL inputs so incidental spacing or trailing newlines
  /// do not discard an active choice, while any content replacement invalidates it.
  static func explicitTargetSource(
    mode: AddTorrentSheet.SourceMode,
    magnetInput: String,
    torrentParseGeneration: Int
  ) -> ExplicitTargetSource {
    switch mode {
    case .magnetOrURL:
      return .magnetOrURL(magnetInput.trimmingCharacters(in: .whitespacesAndNewlines))
    case .torrentFile:
      return .torrentFile(parseGeneration: torrentParseGeneration)
    }
  }

  /// Returns the explicit target server ID only when its bound source matches `currentSource`.
  static func effectiveExplicitTargetServerID(
    _ choice: ExplicitTargetChoice?,
    currentSource: ExplicitTargetSource
  ) -> UUID? {
    guard let choice, choice.source == currentSource else { return nil }
    return choice.serverID
  }

  /// Returns `false` while a `.torrent` file is actively parsing so a user cannot bind an
  /// explicit server choice to an incoming parse generation before its trackers are loaded.
  static func canSelectExplicitTargetServer(
    mode: AddTorrentSheet.SourceMode,
    isParsingTorrentFile: Bool
  ) -> Bool {
    !(mode == .torrentFile && isParsingTorrentFile)
  }

  /// Records an explicit per-import target server choice bound to `source` without switching
  /// global selection.
  ///
  /// Clears any prefilled server query override when selecting a concrete server ID so the
  /// user's explicit choice always takes precedence cleanly.
  static func applyExplicitTargetServerSelection(
    _ serverID: UUID?,
    source: ExplicitTargetSource,
    explicitTargetChoice: inout ExplicitTargetChoice?,
    explicitServerOverride: inout String?
  ) {
    if let serverID {
      explicitTargetChoice = ExplicitTargetChoice(serverID: serverID, source: source)
      explicitServerOverride = nil
    } else {
      explicitTargetChoice = nil
    }
  }

  /// Tracks which browser handoff overrides are bound to a supplied source input.
  struct PrefillOverrideBinding: Equatable, Sendable {
    var source: String?
    var ownsPausedState: Bool = false

    static func normalizedSource(_ rawSource: String?) -> String? {
      guard let trimmed = rawSource?.trimmingCharacters(in: .whitespacesAndNewlines),
        !trimmed.isEmpty
      else {
        return nil
      }
      return trimmed
    }

    init(source: String? = nil, ownsPausedState: Bool = false) {
      self.source = Self.normalizedSource(source)
      self.ownsPausedState = ownsPausedState
    }

    func shouldClear(forMagnetInput newValue: String) -> Bool {
      guard let source else { return false }
      return Self.normalizedSource(newValue) != source
    }
  }

  /// Reports which state groups were cleared while applying a magnet/URL input change.
  struct MagnetInputChangeResult: Equatable, Sendable {
    let clearedTarget: Bool
    let clearedPrefillOverrides: Bool
  }

  /// Updates `magnetInput` and clears `explicitTargetChoice` when its bound source changes.
  ///
  /// Also clears unconditionally when `forceClearTarget` is true (such as on a paste button click).
  /// Returns `true` when an active explicit target choice was cleared and the caller must
  /// recompute target-specific state.
  @discardableResult
  static func applyMagnetInputChange(
    _ newValue: String,
    forceClearTarget: Bool = false,
    magnetInput: inout String,
    explicitTargetChoice: inout ExplicitTargetChoice?
  ) -> Bool {
    magnetInput = newValue
    guard let choice = explicitTargetChoice else { return false }
    let nextSource = explicitTargetSource(
      mode: .magnetOrURL,
      magnetInput: newValue,
      torrentParseGeneration: 0
    )
    guard
      forceClearTarget
        || effectiveExplicitTargetServerID(choice, currentSource: nextSource) == nil
    else {
      return false
    }
    explicitTargetChoice = nil
    return true
  }

  /// Updates `magnetInput`, clears any stale explicit target choice, and drops source-bound
  /// browser handoff overrides when the supplied source is replaced.
  @discardableResult
  static func applyMagnetInputChange(
    _ newValue: String,
    forceClearTarget: Bool = false,
    magnetInput: inout String,
    explicitTargetChoice: inout ExplicitTargetChoice?,
    prefillBinding: inout PrefillOverrideBinding,
    explicitServerOverride: inout String?,
    explicitCategoryOverride: inout String?,
    explicitPausedOverride: inout Bool?,
    startPaused: inout Bool
  ) -> MagnetInputChangeResult {
    let clearedTarget = applyMagnetInputChange(
      newValue,
      forceClearTarget: forceClearTarget,
      magnetInput: &magnetInput,
      explicitTargetChoice: &explicitTargetChoice
    )
    guard prefillBinding.shouldClear(forMagnetInput: newValue) else {
      return MagnetInputChangeResult(
        clearedTarget: clearedTarget,
        clearedPrefillOverrides: false
      )
    }
    explicitServerOverride = nil
    explicitCategoryOverride = nil
    if prefillBinding.ownsPausedState {
      explicitPausedOverride = nil
      startPaused = false
    }
    prefillBinding = PrefillOverrideBinding()
    return MagnetInputChangeResult(
      clearedTarget: clearedTarget,
      clearedPrefillOverrides: true
    )
  }

  /// Clears state derived from an explicit per-import target choice when resetting back to a
  /// held route (`targetPlan == nil`).
  ///
  /// Resets `downloadDirState` only when its origin is `.automatic` or a non-prefill explicit
  /// path bound to `previousTarget`, so untargeted/prefill paths remain intact. Always clears
  /// `directoryTarget` so the next resolved route runs a full target update.
  static func resetAfterClearingExplicitTarget(
    previousTarget: DirectoryTarget?,
    downloadDirState: inout DownloadDirState,
    directoryTarget: inout DirectoryTarget?
  ) {
    switch downloadDirState.origin {
    case .automatic:
      downloadDirState.setAutoFilled("")
    case .explicit(let boundTarget, let isPrefill):
      if !isPrefill, let previousTarget, boundTarget == previousTarget {
        downloadDirState.setAutoFilled("")
      }
    }
    directoryTarget = nil
  }

  /// Applies an incoming browser handoff download directory to `state`.
  ///
  /// Non-empty paths (even if unsafe) are recorded as explicit prefill values bound to
  /// `targetPlan`'s server so subsequent target updates preserve them.
  static func applyPrefillDownloadDir(
    _ rawDownloadDir: String?,
    targetPlan: ImportRoutingPlan?,
    availableCategories: [TorrentCategory],
    sessionDownloadDir: String?,
    to state: inout DownloadDirState,
    categoriesMatchTarget: Bool = false
  ) {
    let trimmedPrefillDir = rawDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let dir = trimmedPrefillDir, !dir.isEmpty {
      let prefillTarget = targetPlan.map { DirectoryTarget($0.targetServer) }
      state.setExplicit(dir, target: prefillTarget, isPrefill: true)
    } else {
      let defaultDir =
        targetPlan.map {
          autoFillDownloadDir(
            plan: $0,
            availableCategories: availableCategories,
            sessionDownloadDir: sessionDownloadDir,
            categoriesMatchTarget: categoriesMatchTarget
          )
        } ?? (sessionDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
      state.setAutoFilled(defaultDir)
    }
  }

  /// Updates download-directory state when the resolved routing target changes.
  ///
  /// Returns the new target when `targetPlan` is ready, or `nil` when the route is held
  /// so a fallback to the selected server is never mistaken for a real server switch.
  @discardableResult
  static func applyRoutingTargetChange(
    targetPlan: ImportRoutingPlan?,
    availableCategories: [TorrentCategory],
    sessionDownloadDir: String?,
    to state: inout DownloadDirState,
    categoriesMatchTarget: Bool = false
  ) -> DirectoryTarget? {
    guard let targetPlan else { return nil }
    let newTarget = DirectoryTarget(targetPlan.targetServer)
    let fallbackDir = autoFillDownloadDir(
      plan: targetPlan,
      availableCategories: availableCategories,
      sessionDownloadDir: sessionDownloadDir,
      categoriesMatchTarget: categoriesMatchTarget
    )
    state.applyTargetChange(to: newTarget, fallbackAutoFillDir: fallbackDir)
    return newTarget
  }

  struct ResolvedDestination: Equatable, Sendable {
    let submittedDownloadDir: String?
    let previewDownloadDir: String
    let category: String?
    let autoManaged: Bool?
    let downloadDirSource: ImportDownloadDirSource
  }

  struct Submission: Equatable, Sendable {
    let plan: ImportRoutingPlan
    let autoManaged: Bool?
  }

  static func resolveDestination(
    plan: ImportRoutingPlan,
    validatedExplicitDir: String?,
    selectedCategory: String,
    autoManagedSelection: Int,
    autoManagedOverride: Bool? = nil,
    availableCategories: [TorrentCategory] = [],
    sessionDownloadDir: String? = nil,
    categoriesMatchTarget: Bool = false
  ) -> ResolvedDestination {
    let targetSupportsCategories = plan.targetServer.capabilities.supportsCategories
    let chosenCategory: String? =
      targetSupportsCategories
      ? (TorrentCategoryUtility.normalizeName(selectedCategory) ?? plan.category)
      : nil
    let chosenAutoManaged: Bool? =
      if let autoManagedOverride, targetSupportsCategories {
        autoManagedOverride
      } else if targetSupportsCategories {
        switch autoManagedSelection {
        case 1: true
        case 2: false
        default: nil
        }
      } else {
        nil
      }

    let dirArg = validatedExplicitDir ?? plan.downloadDir
    let dirSource: ImportDownloadDirSource =
      validatedExplicitDir != nil ? .explicit : plan.downloadDirSource
    let resolvedDirArg: String?
    if targetSupportsCategories, validatedExplicitDir == nil {
      if dirSource == .matchedTrackerPreset {
        // Preserve a matched tracker preset unless the user explicitly enables Auto TMM.
        resolvedDirArg = chosenAutoManaged == true ? nil : dirArg
      } else {
        // Incidental session default: omit savepath unless the user explicitly turns Auto TMM off.
        resolvedDirArg = (chosenCategory != nil || chosenAutoManaged != false) ? nil : dirArg
      }
    } else {
      resolvedDirArg = dirArg
    }

    let previewDownloadDir: String
    if let resolvedDir = resolvedDirArg?.trimmingCharacters(in: .whitespacesAndNewlines),
      !resolvedDir.isEmpty
    {
      previewDownloadDir = resolvedDir
    } else if let chosenCategory {
      if chosenAutoManaged == true,
        !plan.routesAwayFromFallbackServer || categoriesMatchTarget,
        let category = availableCategories.first(where: { $0.name == chosenCategory }),
        let safeCategoryPath = ImportRoutingResolver.validatePathSafety(category.savePath)
      {
        previewDownloadDir = safeCategoryPath
      } else {
        previewDownloadDir = ""
      }
    } else if !plan.routesAwayFromFallbackServer {
      previewDownloadDir =
        sessionDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    } else {
      previewDownloadDir = ""
    }

    return ResolvedDestination(
      submittedDownloadDir: resolvedDirArg,
      previewDownloadDir: previewDownloadDir,
      category: chosenCategory,
      autoManaged: chosenAutoManaged,
      downloadDirSource: resolvedDirArg == nil ? .sessionDefault : dirSource
    )
  }

  /// Normalizes browser-prefilled labels without discarding them based on the selected server.
  static func prefillLabels(from prefill: AddTorrentURLPrefill) -> [String] {
    TorrentLabelUtility.normalizeList(prefill.labels)
  }

  enum TargetLabelSupport: Equatable, Sendable {
    case supported
    case unknown
    case unsupported(rpcVersion: Int?)

    var allowsLabels: Bool {
      switch self {
      case .supported, .unknown:
        true
      case .unsupported:
        false
      }
    }
  }

  enum LabelPreviewNotice: Equatable, Sendable {
    case unverified(serverName: String)
    case unsupported(serverName: String, rpcVersion: Int?, skippedLabels: [String])

    var localizedMessage: String {
      switch self {
      case .unverified(let serverName):
        return L10n.format(
          "Label support on %@ hasn't been checked yet. Labels require Transmission 3.0+ "
            + "(RPC v16+) and will be skipped with a warning if unsupported.",
          SensitiveTextRedactor.redactSensitiveText(serverName)
        )
      case .unsupported(let serverName, let rpcVersion, let skippedLabels):
        let redactedServer = SensitiveTextRedactor.redactSensitiveText(serverName)
        let redactedLabels = SensitiveTextRedactor.redactSensitiveText(
          skippedLabels.joined(separator: ", ")
        )
        if let rpcVersion, rpcVersion > 0 {
          return L10n.format(
            "%@ reports RPC v%lld (requires RPC v16+). Requested labels will not be applied: %@",
            redactedServer,
            rpcVersion,
            redactedLabels
          )
        }
        return L10n.format(
          "%@ does not support labels (requires RPC v16+). "
            + "Requested labels will not be applied: %@",
          redactedServer,
          redactedLabels
        )
      }
    }
  }

  /// Resolves label capability for `targetPlan` without discarding labels when capability is
  /// unknown.
  ///
  /// Uses the selected session's capability when the route stays on the selected profile (or is
  /// held without a target). Returns `.supported` for qBittorrent targets and `.unknown` for
  /// non-selected Transmission targets; `AppState.addTorrentRouted` verifies their RPC version on
  /// submit and warns if labels are skipped.
  static func targetLabelSupport(
    targetPlan: ImportRoutingPlan?,
    selectedProfile: ServerProfile,
    selectedSupportsLabels: Bool,
    selectedRPCVersion: Int? = nil
  ) -> TargetLabelSupport {
    func selectedTransmissionSupport() -> TargetLabelSupport {
      if !selectedSupportsLabels {
        let reportedVersion = selectedRPCVersion.flatMap { $0 > 0 ? $0 : nil }
        return .unsupported(rpcVersion: reportedVersion)
      }
      guard let selectedRPCVersion, selectedRPCVersion > 0 else {
        return .unknown
      }
      return .supported
    }

    guard let targetPlan else {
      return selectedProfile.engine == .qbittorrent ? .supported : selectedTransmissionSupport()
    }
    if targetPlan.targetServer.engine == .qbittorrent {
      return .supported
    }
    if !targetPlan.routesAwayFromFallbackServer
      && targetPlan.targetServer.id == selectedProfile.id
    {
      return selectedTransmissionSupport()
    }
    return .unknown
  }

  /// Resolves whether label controls and submitted labels are enabled for `targetPlan`.
  static func targetSupportsLabels(
    targetPlan: ImportRoutingPlan?,
    selectedProfile: ServerProfile,
    selectedSupportsLabels: Bool,
    selectedRPCVersion: Int? = nil
  ) -> Bool {
    targetLabelSupport(
      targetPlan: targetPlan,
      selectedProfile: selectedProfile,
      selectedSupportsLabels: selectedSupportsLabels,
      selectedRPCVersion: selectedRPCVersion
    ).allowsLabels
  }

  /// Returns a preview notice when requested labels target an unverified or unsupported daemon.
  static func labelPreviewNotice(
    for support: TargetLabelSupport,
    targetServerName: String,
    requestedLabels: [String]
  ) -> LabelPreviewNotice? {
    let normalizedLabels = TorrentLabelUtility.normalizeList(requestedLabels)
    guard !normalizedLabels.isEmpty else { return nil }
    switch support {
    case .supported:
      return nil
    case .unknown:
      return .unverified(serverName: targetServerName)
    case .unsupported(let rpcVersion):
      return .unsupported(
        serverName: targetServerName,
        rpcVersion: rpcVersion,
        skippedLabels: normalizedLabels
      )
    }
  }

  static func makeSubmission(
    basePlan: ImportRoutingPlan,
    validatedExplicitDir: String?,
    labelsInput: String,
    selectedCategory: String,
    autoManagedSelection: Int,
    pausedOverride: Bool? = nil,
    explicitPausedOverride: Bool? = nil,
    autoManagedOverride: Bool? = nil,
    availableCategories: [TorrentCategory] = [],
    sessionDownloadDir: String? = nil,
    categoriesMatchTarget: Bool = false,
    targetSupportsLabels: Bool = true
  ) -> Submission {
    let effectivePaused = pausedOverride ?? explicitPausedOverride ?? basePlan.paused
    let parsedLabels = TorrentLabelUtility.parseInput(labelsInput)
    let finalLabels =
      targetSupportsLabels ? (parsedLabels.isEmpty ? basePlan.labels : parsedLabels) : []
    let destination = resolveDestination(
      plan: basePlan,
      validatedExplicitDir: validatedExplicitDir,
      selectedCategory: selectedCategory,
      autoManagedSelection: autoManagedSelection,
      autoManagedOverride: autoManagedOverride,
      availableCategories: availableCategories,
      sessionDownloadDir: sessionDownloadDir,
      categoriesMatchTarget: categoriesMatchTarget
    )
    let finalBinding = ImportTargetBinding(
      serverID: basePlan.binding.serverID,
      engine: basePlan.binding.engine,
      endpointKey: basePlan.binding.endpointKey,
      serverRevisionKey: basePlan.binding.serverRevisionKey,
      downloadDir: destination.submittedDownloadDir,
      category: destination.category,
      labels: finalLabels,
      paused: effectivePaused,
      matchedProfileID: basePlan.binding.matchedProfileID
    )
    let finalPlan = ImportRoutingPlan(
      targetServer: basePlan.targetServer,
      routesAwayFromFallbackServer: basePlan.routesAwayFromFallbackServer,
      matchedProfile: basePlan.matchedProfile,
      matchedHost: basePlan.matchedHost,
      downloadDir: destination.submittedDownloadDir,
      category: destination.category,
      labels: finalLabels,
      paused: effectivePaused,
      reason: basePlan.reason,
      binding: finalBinding,
      downloadDirSource: destination.downloadDirSource
    )
    return Submission(plan: finalPlan, autoManaged: destination.autoManaged)
  }

  static func autoFillDownloadDir(
    plan: ImportRoutingPlan?,
    availableCategories: [TorrentCategory] = [],
    sessionDownloadDir: String? = nil,
    categoriesMatchTarget: Bool = false
  ) -> String {
    guard let plan else { return "" }
    return resolveDestination(
      plan: plan,
      validatedExplicitDir: nil,
      selectedCategory: "",
      autoManagedSelection: 0,
      availableCategories: availableCategories,
      sessionDownloadDir: sessionDownloadDir,
      categoriesMatchTarget: categoriesMatchTarget
    ).previewDownloadDir
  }

  static func resolveCrossSeedCandidate(
    selectedTorrentID: TorrentID?,
    candidates: [CrossSeedCandidate]
  ) -> CrossSeedCandidate? {
    if let selectedTorrentID,
      let matched = candidates.first(where: { $0.torrentID == selectedTorrentID })
    {
      return matched
    }
    return candidates.first
  }

  struct CrossSeedTargetKey: Equatable, Sendable {
    let target: DirectoryTarget?
    let selectedTarget: DirectoryTarget
    let selectedConnectionRevisionKey: String
    let connectionEpoch: Int
    let isTargetOnSelectedProfile: Bool
  }

  /// Resolves the binding key for cross-seed candidates against `selectedProfile`.
  ///
  /// `isTargetOnSelectedProfile` is `true` only when `targetPlan` is ready and targets
  /// `selectedProfile`'s live connection revision at `connectionEpoch`.
  static func crossSeedTargetKey(
    targetPlan: ImportRoutingPlan?,
    selectedProfile: ServerProfile,
    connectionEpoch: Int
  ) -> CrossSeedTargetKey {
    let target = targetPlan.map { DirectoryTarget($0.targetServer) }
    let selectedTarget = DirectoryTarget(selectedProfile)
    let isOnSelectedProfile =
      targetPlan.map {
        !$0.routesAwayFromFallbackServer
          && $0.targetServer.id == selectedProfile.id
          && $0.binding.matches(liveProfile: selectedProfile)
      } ?? false
    return CrossSeedTargetKey(
      target: target,
      selectedTarget: selectedTarget,
      selectedConnectionRevisionKey: ServerCategoryTarget.connectionRevisionKey(
        for: selectedProfile
      ),
      connectionEpoch: connectionEpoch,
      isTargetOnSelectedProfile: isOnSelectedProfile
    )
  }

  /// Returns cross-seed candidates only when the routed target is ready and matches
  /// `selectedProfile`, so off-selection and held routes never leak another server's paths.
  static func resolveCrossSeedCandidates(
    mode: AddTorrentSheet.SourceMode,
    metadata: TorrentFileMetadata?,
    targetPlan: ImportRoutingPlan?,
    selectedProfile: ServerProfile,
    connectionEpoch: Int,
    selectedTorrents: [Torrent]
  ) -> [CrossSeedCandidate] {
    guard mode == .torrentFile,
      let metadata,
      crossSeedTargetKey(
        targetPlan: targetPlan,
        selectedProfile: selectedProfile,
        connectionEpoch: connectionEpoch
      ).isTargetOnSelectedProfile
    else {
      return []
    }
    return CrossSeedMatcher.findCandidates(for: metadata, in: selectedTorrents)
  }

  /// Verifies that a cross-seed action captured for `expectedKey` still targets the selected
  /// server, its live profile revision, and the same `connectionEpoch` before submitting.
  static func isCrossSeedSubmissionAllowed(
    expectedKey: CrossSeedTargetKey,
    basePlan: ImportRoutingPlan,
    selectedProfile: ServerProfile,
    connectionEpoch: Int
  ) -> Bool {
    let liveKey = crossSeedTargetKey(
      targetPlan: basePlan,
      selectedProfile: selectedProfile,
      connectionEpoch: connectionEpoch
    )
    return liveKey.isTargetOnSelectedProfile && liveKey == expectedKey
  }

  /// Resets `state` to the auto-fill directory for `basePlan` if it holds a stale path.
  static func resetStaleCrossSeedDownloadDirIfNeeded(
    staleDir: String?,
    basePlan: ImportRoutingPlan,
    availableCategories: [TorrentCategory],
    sessionDownloadDir: String?,
    categoriesMatchTarget: Bool = false,
    to state: inout DownloadDirState
  ) {
    let trimmedStale = staleDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let trimmedStale, !trimmedStale.isEmpty,
      state.explicitInput == trimmedStale
    else {
      return
    }
    let fallbackDir = autoFillDownloadDir(
      plan: basePlan,
      availableCategories: availableCategories,
      sessionDownloadDir: sessionDownloadDir,
      categoriesMatchTarget: categoriesMatchTarget
    )
    state.setAutoFilled(fallbackDir)
  }

  struct CrossSeedCandidatesCache: Equatable, Sendable {
    private(set) var targetKey: CrossSeedTargetKey?
    private(set) var candidates: [CrossSeedCandidate] = []
    private(set) var selectedCandidateID: TorrentID?

    mutating func invalidate() {
      targetKey = nil
      candidates = []
      selectedCandidateID = nil
    }

    mutating func update(
      mode: AddTorrentSheet.SourceMode,
      metadata: TorrentFileMetadata?,
      targetPlan: ImportRoutingPlan?,
      selectedProfile: ServerProfile,
      connectionEpoch: Int,
      selectedTorrents: [Torrent]
    ) {
      let nextKey = AddTorrentSheetPolicy.crossSeedTargetKey(
        targetPlan: targetPlan,
        selectedProfile: selectedProfile,
        connectionEpoch: connectionEpoch
      )
      guard mode == .torrentFile,
        metadata != nil,
        nextKey.isTargetOnSelectedProfile
      else {
        invalidate()
        return
      }
      if targetKey != nextKey {
        selectedCandidateID = nil
      }
      targetKey = nextKey
      candidates = AddTorrentSheetPolicy.resolveCrossSeedCandidates(
        mode: mode,
        metadata: metadata,
        targetPlan: targetPlan,
        selectedProfile: selectedProfile,
        connectionEpoch: connectionEpoch,
        selectedTorrents: selectedTorrents
      )
      if let selectedCandidateID,
        !candidates.contains(where: { $0.torrentID == selectedCandidateID })
      {
        self.selectedCandidateID = nil
      }
    }

    mutating func selectCandidate(_ torrentID: TorrentID?, for expectedKey: CrossSeedTargetKey) {
      guard expectedKey.isTargetOnSelectedProfile, targetKey == expectedKey else { return }
      if let torrentID, candidates.contains(where: { $0.torrentID == torrentID }) {
        selectedCandidateID = torrentID
      } else {
        selectedCandidateID = nil
      }
    }

    func visibleCandidates(for expectedKey: CrossSeedTargetKey) -> [CrossSeedCandidate] {
      guard expectedKey.isTargetOnSelectedProfile, targetKey == expectedKey else {
        return []
      }
      return candidates
    }

    func validatedCandidate(
      id torrentID: TorrentID,
      for expectedKey: CrossSeedTargetKey
    ) -> CrossSeedCandidate? {
      visibleCandidates(for: expectedKey).first(where: { $0.torrentID == torrentID })
    }
  }

  static func defaultDownloadDir(
    sessionDownloadDir: String?,
    profilePresets: [String]
  ) -> String {
    if let sessionDir = sessionDownloadDir?.trimmingCharacters(in: .whitespacesAndNewlines),
      !sessionDir.isEmpty
    {
      return sessionDir
    }
    return profilePresets.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  static func shouldAutoUpdateDownloadDir(
    currentText: String,
    lastAutoFilledDir: String
  ) -> Bool {
    let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || trimmed == lastAutoFilledDir
  }

  static func metadataSizeSummary(for metadata: TorrentFileMetadata) -> String {
    guard metadata.hasKnownFileLayout else {
      return L10n.string("Unknown size")
    }
    return Formatters.bytes(metadata.totalSize)
  }

  static func metadataFileCountSummary(for metadata: TorrentFileMetadata) -> String {
    guard metadata.hasKnownFileLayout else {
      return L10n.string("File layout unavailable")
    }
    return metadata.fileCount == 1
      ? L10n.format("%lld file", metadata.fileCount)
      : L10n.format("%lld files", metadata.fileCount)
  }

  static func insufficientSpaceWarning(
    requiredBytes: Int64,
    freeSpace: FreeSpaceResult
  ) -> (required: Int64, available: Int64, shortfall: Int64)? {
    guard requiredBytes > 0, !freeSpace.hasSufficientSpace(for: requiredBytes) else {
      return nil
    }
    return (
      required: requiredBytes,
      available: freeSpace.sizeBytes,
      shortfall: freeSpace.shortfallBytes(for: requiredBytes)
    )
  }
}

struct AddTorrentSheet: View {
  enum SourceMode: String, CaseIterable, Identifiable {
    case torrentFile = ".torrent File"
    case magnetOrURL = "Magnet / URL"

    var id: String { rawValue }

    var localizedTitle: String {
      L10n.string(rawValue)
    }
  }

  private enum FreeSpaceProbeState: Equatable {
    case idle
    case checking
    case loaded(FreeSpaceResult)
    case unavailable(String)
  }

  private struct FreeSpaceQueryKey: Equatable {
    let target: AddTorrentSheetPolicy.DirectoryTarget?
    let isConnected: Bool
    let path: String
  }

  private struct CategoryFetchKey: Equatable {
    let target: ServerCategoryTarget?
    let isSelectedProfile: Bool
    let isAddressable: Bool
  }

  @Environment(AppState.self) private var appState
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var mode: SourceMode = .torrentFile
  @State private var parsedMetadata: TorrentFileMetadata?
  @State private var selectedFileIndices: Set<Int> = []
  @State private var fileTreeNodes: [TorrentFileTreeNode] = []
  @State private var fileSizesByIndex: [Int: Int64] = [:]
  @State private var expandedDirectoryIDs: Set<String> = []
  @State private var isFileListExpanded: Bool = false
  @State private var fileSearchQuery: String = ""
  @State private var cachedAllDirectoryIDs: Set<String> = []
  @State private var cachedDisplayedNodes: [TorrentFileTreeNode] = []
  @State private var cachedEffectiveExpandedIDs: Set<String> = []
  @State private var cachedVisibleRows: [FlattenedTorrentFileRow] = []
  @State private var cachedMatchingIndices: [Int] = []
  @State private var cachedMatchingSelectedCount: Int = 0
  @State private var cachedSelectionSummary: TorrentFileSelectionSummary = .empty
  @State private var cachedSelectedTotalSize: Int64 = 0
  @State private var sourceCameFromWatchFolder: Bool = false
  @State private var parsedSourceSignature: WatchFolderMonitor.FileSignature?
  @State private var magnetInput: String = ""
  @State private var downloadDirState = AddTorrentSheetPolicy.DownloadDirState()
  @State private var directoryTarget: AddTorrentSheetPolicy.DirectoryTarget?
  @State private var labelsInput: String = ""
  @State private var selectedCategory: String = ""
  @State private var selectedCategoryTarget: ServerCategoryTarget?
  @State private var autoManagedSelection: Int = 0  // 0: Preserve default, 1: On, 2: Off
  @State private var targetCategoriesState = AddTorrentSheetPolicy.TargetCategoryCache()
  @State private var nestedCategoryManagerTarget: ServerCategoryTarget?
  @State private var nestedCategoryManagerInitialName: String?
  @State private var nestedCategoryManagerInitialCategories: [TorrentCategory] = []
  @State private var startPaused: Bool = false
  @State private var isSubmitting: Bool = false
  @State private var isParsingTorrentFile: Bool = false
  @State private var torrentParseTask: Task<Void, Never>?
  @State private var torrentParseGeneration: Int = 0
  @State private var isDropTargeted: Bool = false
  @State private var errorMessage: String?
  @State private var freeSpaceState: FreeSpaceProbeState = .idle
  @State private var hasCompletedInitialSpaceProbe: Bool = false
  @State private var crossSeedCache = AddTorrentSheetPolicy.CrossSeedCandidatesCache()
  @State private var explicitServerOverride: String?
  @State private var explicitTargetChoice: AddTorrentSheetPolicy.ExplicitTargetChoice?
  @State private var explicitCategoryOverride: String?
  @State private var explicitPausedOverride: Bool?
  @State private var prefillOverrideBinding = AddTorrentSheetPolicy.PrefillOverrideBinding()

  private var currentTrackerInputs: [String] {
    switch mode {
    case .torrentFile:
      guard let meta = parsedMetadata else { return [] }
      return ImportRoutingResolver.extractTrackerHosts(from: meta)
    case .magnetOrURL:
      return ImportRoutingResolver.extractTrackerHosts(fromSource: magnetInput)
    }
  }

  private func explicitInputDownloadDir(override: String? = nil) -> String? {
    let trimmedOverrideDir = override?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let trimmedOverrideDir, !trimmedOverrideDir.isEmpty {
      return trimmedOverrideDir
    }
    return downloadDirState.explicitInput
  }

  private var currentExplicitTargetSource: AddTorrentSheetPolicy.ExplicitTargetSource {
    AddTorrentSheetPolicy.explicitTargetSource(
      mode: mode,
      magnetInput: magnetInput,
      torrentParseGeneration: torrentParseGeneration
    )
  }

  private var effectiveExplicitTargetServerID: UUID? {
    AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
      explicitTargetChoice,
      currentSource: currentExplicitTargetSource
    )
  }

  private func routingDecision(
    entryPoint: ImportRoutingEntryPoint? = nil,
    explicitDownloadDir: String?,
    explicitServerID: UUID? = nil,
    explicitServerQuery: String? = nil,
    explicitCategory: String? = nil,
    explicitLabels: [String]? = nil,
    explicitPaused: Bool? = nil,
    defaultPaused: Bool? = nil
  ) -> ImportRoutingDecision {
    let resolvedEntryPoint =
      entryPoint ?? (appState.pendingAddTorrentPrefill != nil ? .browserHandoff : .interactiveSheet)
    let resolvedLabels = explicitLabels ?? TorrentLabelUtility.parseInput(labelsInput)
    return appState.resolveImportRouting(
      entryPoint: resolvedEntryPoint,
      trackerInputs: currentTrackerInputs,
      explicitServerQuery: explicitServerQuery ?? explicitServerOverride,
      explicitServerID: explicitServerID ?? effectiveExplicitTargetServerID,
      explicitDownloadDir: explicitDownloadDir,
      explicitCategory: explicitCategory ?? explicitCategoryOverride,
      explicitLabels: resolvedLabels,
      explicitPaused: explicitPaused ?? explicitPausedOverride,
      defaultPaused: defaultPaused ?? startPaused
    )
  }

  private func initialAutoFillDownloadDir(
    entryPoint: ImportRoutingEntryPoint? = nil,
    explicitServerQuery: String? = nil,
    explicitCategory: String? = nil,
    explicitLabels: [String]? = nil,
    explicitPaused: Bool? = nil,
    defaultPaused: Bool? = nil
  ) -> String {
    let decision = routingDecision(
      entryPoint: entryPoint,
      explicitDownloadDir: nil,
      explicitServerQuery: explicitServerQuery,
      explicitCategory: explicitCategory,
      explicitLabels: explicitLabels,
      explicitPaused: explicitPaused,
      defaultPaused: defaultPaused
    )
    if let plan = decision.plan {
      let controls = categoryControls(for: plan)
      let targetSessionDir =
        plan.routesAwayFromFallbackServer ? nil : appState.sessionConfig?.downloadDir
      return AddTorrentSheetPolicy.autoFillDownloadDir(
        plan: plan,
        availableCategories: controls.categories,
        sessionDownloadDir: targetSessionDir,
        categoriesMatchTarget: controls.categoriesMatchTarget
      )
    }
    return appState.sessionConfig?.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  private var currentRoutingDecision: ImportRoutingDecision {
    routingDecision(explicitDownloadDir: explicitInputDownloadDir())
  }

  private func categoryControls(
    for plan: ImportRoutingPlan?
  ) -> AddTorrentSheetPolicy.CategoryControlsState {
    let canAddress =
      plan.map { appState.canAddressCategories(for: ServerCategoryTarget($0.targetServer)) }
      ?? false
    return AddTorrentSheetPolicy.resolveCategoryControls(
      targetPlan: plan,
      canAddressTarget: canAddress,
      selectedProfileID: appState.selectedProfileID,
      selectedProfileCategories: appState.serverCategories,
      remoteCache: targetCategoriesState,
      selectedCategory: selectedCategory,
      selectedCategoryTarget: selectedCategoryTarget,
      autoManagedSelection: autoManagedSelection
    )
  }

  private var currentCategoryControls: AddTorrentSheetPolicy.CategoryControlsState {
    categoryControls(for: routingTargetPlan)
  }

  private func targetLabelSupport(
    for plan: ImportRoutingPlan?
  ) -> AddTorrentSheetPolicy.TargetLabelSupport {
    AddTorrentSheetPolicy.targetLabelSupport(
      targetPlan: plan,
      selectedProfile: appState.selectedProfile,
      selectedSupportsLabels: appState.supportsLabels,
      selectedRPCVersion: appState.sessionConfig?.rpcVersion
    )
  }

  private func targetSupportsLabels(for plan: ImportRoutingPlan?) -> Bool {
    targetLabelSupport(for: plan).allowsLabels
  }

  private var currentTargetSupportsLabels: Bool {
    targetSupportsLabels(for: routingTargetPlan)
  }

  private var targetCategoryTarget: ServerCategoryTarget? {
    routingTargetPlan.map { ServerCategoryTarget($0.targetServer) }
  }

  private var targetCategoryFetchKey: CategoryFetchKey {
    let target = targetCategoryTarget
    return CategoryFetchKey(
      target: target,
      isSelectedProfile: target?.profileID == appState.selectedProfileID,
      isAddressable: target.map { appState.canAddressCategories(for: $0) } ?? false
    )
  }

  private var resolvedCurrentDestination: AddTorrentSheetPolicy.ResolvedDestination? {
    guard let plan = currentRoutingDecision.plan else { return nil }
    let controls = categoryControls(for: plan)
    let targetSessionDir =
      plan.routesAwayFromFallbackServer ? nil : appState.sessionConfig?.downloadDir
    let validatedExplicitDir = explicitInputDownloadDir().flatMap(
      ImportRoutingResolver.validatePathSafety
    )
    return AddTorrentSheetPolicy.resolveDestination(
      plan: plan,
      validatedExplicitDir: validatedExplicitDir,
      selectedCategory: controls.selectedCategory,
      autoManagedSelection: controls.autoManagedSelection,
      availableCategories: controls.categories,
      sessionDownloadDir: targetSessionDir,
      categoriesMatchTarget: controls.categoriesMatchTarget
    )
  }

  private var resolvedAutoFillTarget: String? {
    resolvedCurrentDestination?.previewDownloadDir
  }

  private func syncAutoFilledDownloadDir() {
    guard let nextDir = resolvedAutoFillTarget else { return }
    downloadDirState.syncAutoFill(nextDir: nextDir)
  }

  private var routingTargetPlan: ImportRoutingPlan? {
    routingDecision(explicitDownloadDir: nil).plan
  }

  private var observedRoutingTarget: AddTorrentSheetPolicy.DirectoryTarget? {
    routingTargetPlan.map { AddTorrentSheetPolicy.DirectoryTarget($0.targetServer) }
  }

  private var effectiveTargetServer: ServerProfile {
    currentRoutingDecision.plan?.targetServer ?? appState.selectedProfile
  }

  private var isRoutedAwayFromSelectedServer: Bool {
    currentRoutingDecision.plan?.routesAwayFromFallbackServer == true
  }

  private func clearPrefillOverrides() {
    let hadExplicitTarget = explicitTargetChoice != nil
    if prefillOverrideBinding.ownsPausedState {
      startPaused = false
    }
    prefillOverrideBinding = AddTorrentSheetPolicy.PrefillOverrideBinding()
    explicitServerOverride = nil
    explicitCategoryOverride = nil
    explicitPausedOverride = nil
    if hadExplicitTarget {
      clearExplicitTargetServer()
    }
    let fallbackDir = routingTargetPlan != nil ? initialAutoFillDownloadDir() : ""
    downloadDirState.clearPrefillIfNeeded(fallbackAutoFillDir: fallbackDir)
  }

  private func resetTargetStateAfterClearingExplicitTarget(
    previousTarget: AddTorrentSheetPolicy.DirectoryTarget?
  ) {
    if routingTargetPlan != nil {
      applyCurrentRoutingTargetChange()
    } else {
      AddTorrentSheetPolicy.resetAfterClearingExplicitTarget(
        previousTarget: previousTarget,
        downloadDirState: &downloadDirState,
        directoryTarget: &directoryTarget
      )
      selectedCategory = ""
      selectedCategoryTarget = nil
      autoManagedSelection = 0
      freeSpaceState = .idle
      hasCompletedInitialSpaceProbe = false
      errorMessage = nil
    }
  }

  private func clearExplicitTargetServer() {
    guard explicitTargetChoice != nil else { return }
    let previousTarget = directoryTarget
    explicitTargetChoice = nil
    resetTargetStateAfterClearingExplicitTarget(previousTarget: previousTarget)
  }

  private func clearExplicitTargetServerIfSourceChanged() {
    guard let choice = explicitTargetChoice,
      AddTorrentSheetPolicy.effectiveExplicitTargetServerID(
        choice,
        currentSource: currentExplicitTargetSource
      ) == nil
    else {
      return
    }
    clearExplicitTargetServer()
  }

  private func applyMagnetInputChange(_ newValue: String, forceClearTarget: Bool = false) {
    let previousTarget = directoryTarget
    let outcome = AddTorrentSheetPolicy.applyMagnetInputChange(
      newValue,
      forceClearTarget: forceClearTarget,
      magnetInput: &magnetInput,
      explicitTargetChoice: &explicitTargetChoice,
      prefillBinding: &prefillOverrideBinding,
      explicitServerOverride: &explicitServerOverride,
      explicitCategoryOverride: &explicitCategoryOverride,
      explicitPausedOverride: &explicitPausedOverride,
      startPaused: &startPaused
    )
    if outcome.clearedPrefillOverrides {
      let fallbackDir = routingTargetPlan != nil ? initialAutoFillDownloadDir() : ""
      downloadDirState.clearPrefillIfNeeded(fallbackAutoFillDir: fallbackDir)
    }
    if outcome.clearedTarget || outcome.clearedPrefillOverrides {
      resetTargetStateAfterClearingExplicitTarget(previousTarget: previousTarget)
    }
    if forceClearTarget {
      errorMessage = nil
    }
  }

  private var magnetInputBinding: Binding<String> {
    Binding(
      get: { magnetInput },
      set: { applyMagnetInputChange($0, forceClearTarget: false) }
    )
  }

  private func selectExplicitTargetServer(_ serverID: UUID?) {
    guard let serverID else {
      clearExplicitTargetServer()
      return
    }
    guard
      AddTorrentSheetPolicy.canSelectExplicitTargetServer(
        mode: mode,
        isParsingTorrentFile: isParsingTorrentFile
      )
    else {
      return
    }
    AddTorrentSheetPolicy.applyExplicitTargetServerSelection(
      serverID,
      source: currentExplicitTargetSource,
      explicitTargetChoice: &explicitTargetChoice,
      explicitServerOverride: &explicitServerOverride
    )
    applyCurrentRoutingTargetChange()
  }

  private func applyCurrentRoutingTargetChange() {
    let nextPlan = routingTargetPlan
    let nextControls = categoryControls(for: nextPlan)
    let nextSessionDir =
      nextPlan?.routesAwayFromFallbackServer == false
      ? appState.sessionConfig?.downloadDir : nil
    guard
      let newTarget = AddTorrentSheetPolicy.applyRoutingTargetChange(
        targetPlan: nextPlan,
        availableCategories: nextControls.categories,
        sessionDownloadDir: nextSessionDir,
        to: &downloadDirState,
        categoriesMatchTarget: nextControls.categoriesMatchTarget
      )
    else {
      return
    }
    directoryTarget = newTarget
    selectedCategory = ""
    selectedCategoryTarget = nil
    autoManagedSelection = 0
    freeSpaceState = .idle
    hasCompletedInitialSpaceProbe = false
    errorMessage = nil
  }

  private var startPausedBinding: Binding<Bool> {
    Binding(
      get: { explicitPausedOverride ?? currentRoutingDecision.plan?.paused ?? startPaused },
      set: { newValue in
        startPaused = newValue
        explicitPausedOverride = newValue
        prefillOverrideBinding.ownsPausedState = false
      }
    )
  }

  private var crossSeedTargetKey: AddTorrentSheetPolicy.CrossSeedTargetKey {
    AddTorrentSheetPolicy.crossSeedTargetKey(
      targetPlan: routingTargetPlan,
      selectedProfile: appState.selectedProfile,
      connectionEpoch: appState.connectionEpoch
    )
  }

  private var displayedCrossSeedCandidates: [CrossSeedCandidate] {
    guard mode == .torrentFile, parsedMetadata != nil else { return [] }
    return crossSeedCache.visibleCandidates(for: crossSeedTargetKey)
  }

  private func rebuildCrossSeedCandidatesCache() {
    crossSeedCache.update(
      mode: mode,
      metadata: parsedMetadata,
      targetPlan: routingTargetPlan,
      selectedProfile: appState.selectedProfile,
      connectionEpoch: appState.connectionEpoch,
      selectedTorrents: appState.torrents
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      // Header
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Add Torrent")
            .font(.title3.weight(.semibold))
          if case .conflictingProfiles = currentRoutingDecision.hold?.reason {
            Text(L10n.string("Choose a server…"))
              .font(.caption)
              .foregroundStyle(.orange)
          } else {
            let profile = effectiveTargetServer
            Text(L10n.format("Target server: %@ (%@)", profile.name, profile.displayAddress))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        Spacer()
        Picker("Source", selection: $mode) {
          ForEach(SourceMode.allCases) { item in
            Text(item.localizedTitle).tag(item)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 220)
        .accessibilityLabel(L10n.string("Source"))
        .accessibilityValue(mode.localizedTitle)
      }

      // Source content
      if mode == .torrentFile {
        torrentFileSection
        let crossSeedCandidates = displayedCrossSeedCandidates
        if !crossSeedCandidates.isEmpty {
          crossSeedMatchBanner(candidates: crossSeedCandidates)
        }
      } else {
        magnetSection
      }

      Divider()

      // Routing preview / hold banner
      routingSummaryBanner

      // Download directory & presets
      downloadDirSection

      // Optional category & auto-management (bound to resolved target)
      if currentCategoryControls.isVisible {
        categorySection
      }

      // Optional labels (enabled when resolved target supports labels/tags)
      if currentTargetSupportsLabels {
        labelsSection
      }

      Toggle("Add in paused state (verify settings before announcing)", isOn: startPausedBinding)
        .font(.callout)

      if isBlockedByPTSafeMode {
        ptSafeModeWarningBanner
      }

      if let warning = insufficientSpaceWarning {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
          VStack(alignment: .leading, spacing: 2) {
            Text("Insufficient Disk Space on Target Path")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
            Text(
              L10n.format(
                "This torrent requires %@, but only %@ is available (%@ short). You can still "
                  + "add it paused or for cross-seeding.",
                Formatters.bytes(warning.required),
                Formatters.bytes(warning.available),
                Formatters.bytes(warning.shortfall)
              )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
          Spacer()
        }
        .padding(10)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.orange.opacity(0.11))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.75)
        )
      }

      if let errorMessage {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
          Text(errorMessage)
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
      }

      HStack {
        if appState.profiles.count > 1 {
          Button(L10n.string("Review on Multiple Servers…")) {
            openMultiServerReview()
          }
          .buttonStyle(.bordered)
          .disabled(
            multiServerReviewSource == nil
              || isSubmitting
              || isParsingTorrentFile
              || appState.isMultiServerImportExecuting
          )
        }
        Spacer()
        Button("Cancel", role: .cancel) {
          clearPendingAndDismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button {
          Task { await submit() }
        } label: {
          if isSubmitting {
            ProgressView()
              .controlSize(.small)
              .frame(width: 70)
          } else {
            Text("Add Torrent")
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSubmit || isSubmitting || isParsingTorrentFile || isBlockedByPTSafeMode)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 560)
    .onAppear {
      directoryTarget = activeDirectoryTarget
      initializeFromPendingState()
    }
    .onDisappear {
      torrentParseTask?.cancel()
      torrentParseTask = nil
    }
    .task(id: freeSpaceQueryKey) {
      await queryFreeSpace(for: freeSpaceQueryKey)
    }
    .task(id: targetCategoryFetchKey) {
      await fetchTargetCategories(for: targetCategoryFetchKey)
    }
    .sheet(
      item: $nestedCategoryManagerTarget,
      onDismiss: {
        nestedCategoryManagerInitialName = nil
        nestedCategoryManagerInitialCategories = []
      }
    ) { boundTarget in
      CategoryManagerSheet(
        boundTarget: boundTarget,
        initialEditingName: nestedCategoryManagerInitialName,
        initialCategories: nestedCategoryManagerInitialCategories,
        onCategoriesUpdated: { updatedTarget, updatedCategories in
          guard targetCategoryTarget == updatedTarget else { return }
          if updatedTarget.profileID != appState.selectedProfileID {
            targetCategoriesState.finishLoad(
              for: updatedTarget,
              categories: updatedCategories
            )
          }
          if selectedCategoryTarget == updatedTarget,
            !selectedCategory.isEmpty,
            !updatedCategories.contains(where: { $0.name == selectedCategory })
          {
            selectedCategory = ""
          }
        }
      )
      .environment(appState)
      .environment(\.locale, appState.languageMode.effectiveLocale)
      .preferredColorScheme(appState.appearanceMode.colorScheme)
    }
    .onChange(of: appState.pendingTorrentFileURL) { _, newURL in
      if let newURL {
        clearPrefillOverrides()
        mode = .torrentFile
        loadTorrentFile(url: newURL, fromWatchFolder: appState.pendingTorrentFromWatchFolder)
      }
    }
    .onChange(of: appState.pendingMagnetURL) { _, newMagnet in
      if let newMagnet, !newMagnet.isEmpty {
        if appState.pendingAddTorrentPrefill == nil {
          clearPrefillOverrides()
        }
        torrentParseTask?.cancel()
        torrentParseTask = nil
        isParsingTorrentFile = false
        sourceCameFromWatchFolder = false
        parsedSourceSignature = nil
        mode = .magnetOrURL
        applyMagnetInputChange(newMagnet)
        errorMessage = nil
        rebuildCrossSeedCandidatesCache()
      }
    }
    .onChange(of: appState.pendingAddTorrentPrefill) { _, newPrefill in
      if let newPrefill {
        applyURLPrefill(newPrefill)
      } else {
        clearPrefillOverrides()
      }
    }
    .onChange(of: mode) { _, _ in
      clearExplicitTargetServer()
      rebuildCrossSeedCandidatesCache()
    }
    .onChange(of: appState.torrents) { _, _ in
      rebuildCrossSeedCandidatesCache()
    }
    .onChange(of: fileTreeNodes) { _, _ in
      rebuildTreeStructureCache()
    }
    .onChange(of: fileSearchQuery) { _, _ in
      rebuildDisplayedTreeCache()
    }
    .onChange(of: expandedDirectoryIDs) { _, _ in
      rebuildVisibleRowsCache()
    }
    .onChange(of: selectedFileIndices) { _, _ in
      rebuildSelectionSummaryCache()
    }
    .onChange(of: observedRoutingTarget) { _, nextTarget in
      guard nextTarget != directoryTarget else { return }
      applyCurrentRoutingTargetChange()
    }
    .onChange(of: crossSeedTargetKey) { _, _ in
      crossSeedCache.invalidate()
      rebuildCrossSeedCandidatesCache()
    }
    .onChange(of: targetCategoryTarget) { _, nextTarget in
      if targetCategoriesState.target != nextTarget {
        targetCategoriesState.reset(to: nil)
      }
      if selectedCategoryTarget != nextTarget {
        selectedCategory = ""
        selectedCategoryTarget = nil
        autoManagedSelection = 0
      }
    }
    .onChange(of: resolvedAutoFillTarget) { _, _ in
      syncAutoFilledDownloadDir()
    }
    .onChange(of: appState.sessionConfig?.downloadDir) { _, _ in
      guard !isRoutedAwayFromSelectedServer else { return }
      syncAutoFilledDownloadDir()
    }
  }

  private var isBlockedByPTSafeMode: Bool {
    guard let plan = currentRoutingDecision.plan, !plan.routesAwayFromFallbackServer else {
      return false
    }
    return AddTorrentPTSafePolicy.isUnpausedAddBlocked(
      ptSafeModeEnabled: appState.ptSafeModeEnabled,
      startPaused: plan.paused,
      isPTSafe: appState.isPTSafe
    )
  }

  @ViewBuilder
  private var ptSafeModeWarningBanner: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "shield.lefthalf.filled")
        .foregroundStyle(.orange)
      VStack(alignment: .leading, spacing: 4) {
        Text("PT Safe Mode Guard Active")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.orange)
        Text(ptSafeModeWarningDetail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if appState.connectionState.isConnected {
          Button("Enforce PT Safe Mode Now") {
            Task { await appState.enforcePTSafeModeNow() }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
      Spacer()
    }
    .padding(10)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(Color.orange.opacity(0.11))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.75)
    )
  }

  private var ptSafeModeWarningDetail: String {
    if appState.isPTSafe == false,
      let unsafe = appState.sessionConfig?.unsafeProtocols,
      !unsafe.isEmpty
    {
      return L10n.format(
        "Cannot add unpaused while %@ enabled. Enforce PT Safe Mode or enable Add in paused state.",
        unsafe.joined(separator: ", ")
      )
    }
    return L10n.string(
      "Cannot add unpaused until PT Safe Mode is verified. Connect and verify the daemon, "
        + "or enable Add in paused state."
    )
  }

  private var torrentFileSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      if isParsingTorrentFile {
        VStack(spacing: 10) {
          ProgressView()
            .controlSize(.regular)
          Text("Parsing .torrent file...")
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )
      } else if let meta = parsedMetadata {
        VStack(alignment: .leading, spacing: 8) {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: "doc.fill")
              .font(.system(size: 24))
              .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 3) {
              Text(meta.name)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(2)

              HStack(spacing: 10) {
                Text(AddTorrentSheetPolicy.metadataSizeSummary(for: meta))
                  .monospacedDigit()
                Text("·")
                Text(AddTorrentSheetPolicy.metadataFileCountSummary(for: meta))
                  .monospacedDigit()

                if let host = meta.trackerHost {
                  Text("·")
                  Text(host)
                }
              }
              .font(.caption)
              .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 4) {
              Image(systemName: meta.isPrivate ? "lock.fill" : "globe")
                .font(.system(size: 9.5))
              Text(meta.isPrivate ? L10n.string("Private") : L10n.string("Public"))
                .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
              Capsule().fill(
                meta.isPrivate ? Color.green.opacity(0.14) : Color.secondary.opacity(0.12))
            )
            .foregroundStyle(meta.isPrivate ? Color.green : Color.secondary)
          }

          HStack {
            if let path = meta.sourceURL?.lastPathComponent {
              Text(path)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }
            Spacer()
            Button("Choose Another...") {
              chooseTorrentFile()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }

          if !meta.hasKnownFileLayout {
            HStack(alignment: .top, spacing: 6) {
              Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.orange)
              Text(
                L10n.string(
                  "This torrent has an unsupported or incomplete file layout. "
                    + "Total size, file selection, and disk-space warnings may be incomplete."
                )
              )
              .font(.caption2)
              .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.orange.opacity(0.1))
            )
          }

          if !meta.files.isEmpty {
            Divider()
            fileSelectionSection(for: meta)
          }
        }
        .padding(12)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
        )
      } else {
        VStack(spacing: 10) {
          Image(systemName: "arrow.down.doc")
            .font(.system(size: 28, weight: .light))
            .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)

          Text("Drop a .torrent file here or browse from disk")
            .font(.callout.weight(.medium))

          Button("Choose .torrent File...") {
            chooseTorrentFile()
          }
          .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isDropTargeted ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.03))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(
              isDropTargeted ? Color.accentColor : Color.primary.opacity(0.15),
              style: StrokeStyle(lineWidth: 1.25, dash: [6, 4])
            )
        )
      }
    }
    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
      handleLocalFileDrop(providers: providers)
    }
  }

  private var magnetSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Magnet link or .torrent URL")
          .font(.caption.weight(.medium))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          if let pasted = NSPasteboard.general.string(forType: .string) {
            applyMagnetInputChange(
              pasted.trimmingCharacters(in: .whitespacesAndNewlines),
              forceClearTarget: true
            )
          }
        } label: {
          Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
      }

      TextEditor(text: magnetInputBinding)
        .font(.system(size: 12, design: .monospaced))
        .frame(height: 84)
        .padding(6)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.75)
        )
    }
  }

  private var downloadDirSection: some View {
    let targetProfile = effectiveTargetServer
    let isSelectedTarget = targetProfile.id == appState.selectedProfile.id
    let targetSuggestions: [DownloadDirectorySuggestion] =
      isSelectedTarget
      ? appState.downloadDirSuggestionsForActiveServer
      : DownloadDirectoryCatalog.buildSuggestions(
        sessionDownloadDir: nil,
        savedPresets: targetProfile.downloadDirPresets,
        discovered: []
      )
    let currentDownloadDir = downloadDirState.text
    let normalizedInput = DownloadDirectoryCatalog.normalizePath(currentDownloadDir)
    let isExistingPreset =
      isSelectedTarget
      ? appState.isSavedDownloadDirPreset(currentDownloadDir)
      : targetProfile.downloadDirPresets
        .compactMap(DownloadDirectoryCatalog.normalizePath)
        .contains(normalizedInput ?? "")
    let canSavePreset =
      currentRoutingDecision.isReady && isSelectedTarget
      && directoryTarget == activeDirectoryTarget
      && normalizedInput != nil && !isExistingPreset
    let downloadDirBinding = Binding<String>(
      get: { downloadDirState.text },
      set: { newValue in
        downloadDirState.setUserText(
          newValue,
          target: observedRoutingTarget
        )
      }
    )
    return DownloadDirectoryPickerSection(
      titleKey: "Download Directory",
      placeholderKey: "Daemon default directory",
      path: downloadDirBinding,
      suggestions: targetSuggestions,
      canSavePreset: canSavePreset,
      onSavePreset: {
        guard currentRoutingDecision.isReady, isSelectedTarget,
          directoryTarget == activeDirectoryTarget
        else { return }
        appState.addDownloadDirPreset(downloadDirState.text)
      },
      isLocalServer: targetProfile.isLocal,
      onBrowse: {
        chooseDownloadDirectory()
      },
      onSelectPath: { selected in
        downloadDirState.setUserSelection(
          selected,
          target: observedRoutingTarget
        )
      },
      trailingBadge: {
        freeSpaceBadge
      }
    )
  }

  private var categorySection: some View {
    let controls = currentCategoryControls
    let pickerCategory = controls.selectedCategory
    let needsTemporaryCategoryOption =
      !pickerCategory.isEmpty
      && !controls.categories.contains(where: { $0.name == pickerCategory })
    let categoryBinding = Binding<String>(
      get: { pickerCategory },
      set: { newValue in
        guard let target = controls.target, controls.isManagementEnabled else { return }
        AddTorrentSheetPolicy.applyCategorySelection(
          newValue,
          target: target,
          explicitCategoryOverride: &explicitCategoryOverride,
          selectedCategory: &selectedCategory,
          selectedCategoryTarget: &selectedCategoryTarget
        )
      }
    )
    let autoManagedBinding = Binding<Int>(
      get: { controls.autoManagedSelection },
      set: { newValue in
        guard let target = controls.target, controls.isManagementEnabled else { return }
        autoManagedSelection = newValue
        selectedCategoryTarget = target
      }
    )

    return VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Category (optional)")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        if controls.isLoading {
          ProgressView()
            .controlSize(.mini)
        }
        Spacer()
        Button("Manage…") {
          guard let target = controls.target, controls.isManagementEnabled else { return }
          nestedCategoryManagerInitialName = TorrentCategoryUtility.normalizeName(
            controls.selectedCategory
          )
          nestedCategoryManagerInitialCategories = controls.categories
          nestedCategoryManagerTarget = target
        }
        .buttonStyle(.link)
        .font(.caption2)
        .disabled(!controls.isManagementEnabled)
      }

      HStack(spacing: 10) {
        Picker("Category", selection: categoryBinding) {
          Text("Uncategorized").tag("")
          if needsTemporaryCategoryOption {
            Text(pickerCategory).tag(pickerCategory)
          }
          ForEach(controls.categories) { category in
            Text(category.name).tag(category.name)
          }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity)
        .disabled(!controls.isManagementEnabled)

        Picker("Auto Management", selection: autoManagedBinding) {
          Text("Default TMM").tag(0)
          Text("Auto TMM On").tag(1)
          Text("Auto TMM Off").tag(2)
        }
        .labelsHidden()
        .frame(width: 140)
        .disabled(!controls.isManagementEnabled)
      }

      if let categoryError = controls.errorMessage {
        Text(categoryError)
          .font(.caption2)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      } else if !controls.isManagementEnabled, controls.target != nil {
        Text("The target server changed or is no longer available for category management.")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var labelsSection: some View {
    let parsedCurrent = Set(TorrentLabelUtility.parseInput(labelsInput).map { $0.lowercased() })
    let chips = TorrentLabelUtility.normalizeList(
      appState.knownLabels + TorrentLabelUtility.suggestedLabels
    )

    return VStack(alignment: .leading, spacing: 6) {
      Text("Labels (optional, comma-separated)")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)

      TextField("e.g. Movies, Cross-Seed", text: $labelsInput)
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12))

      if !chips.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(chips, id: \.self) { label in
              let isIncluded = parsedCurrent.contains(label.lowercased())
              Button {
                toggleDraftLabel(label)
              } label: {
                HStack(spacing: 3) {
                  Image(systemName: isIncluded ? "checkmark" : "plus")
                    .font(.system(size: 9, weight: .bold))
                  Text(label)
                    .font(.caption2.weight(.medium))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                  Capsule().fill(
                    isIncluded ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .foregroundStyle(isIncluded ? Color.accentColor : .secondary)
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
    }
  }

  private func toggleDraftLabel(_ label: String) {
    let current = TorrentLabelUtility.parseInput(labelsInput)
    let updated: [String]
    if current.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
      updated = TorrentLabelUtility.removing(label, from: current)
    } else {
      updated = TorrentLabelUtility.merging(existing: current, adding: [label])
    }
    labelsInput = updated.joined(separator: ", ")
  }

  @ViewBuilder
  private func targetServerPickerRow(isResolvingConflict: Bool) -> some View {
    let selectionBinding = Binding<UUID?>(
      get: { effectiveExplicitTargetServerID },
      set: { selectExplicitTargetServer($0) }
    )
    HStack(spacing: 8) {
      Text("Target Server")
        .font(.caption.weight(.medium))
        .foregroundStyle(isResolvingConflict ? .primary : .secondary)
      Picker("Target Server", selection: selectionBinding) {
        if effectiveExplicitTargetServerID == nil {
          Text(L10n.string("Choose a server…")).tag(Optional<UUID>.none)
        }
        ForEach(appState.profiles) { profile in
          let isHeld = appState.isServerHeldForRouting(profile.id)
          let label =
            isHeld
            ? "\(profile.name) (\(profile.displayAddress)) — \(L10n.string("Unavailable"))"
            : "\(profile.name) (\(profile.displayAddress))"
          Text(label)
            .tag(Optional(profile.id))
            .disabled(isHeld)
        }
      }
      .labelsHidden()
      .frame(maxWidth: .infinity, alignment: .leading)
      .disabled(
        !AddTorrentSheetPolicy.canSelectExplicitTargetServer(
          mode: mode,
          isParsingTorrentFile: isParsingTorrentFile
        )
      )
      if !isResolvingConflict {
        Button("Reset") {
          selectExplicitTargetServer(nil)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
      }
    }
  }

  @ViewBuilder
  private var routingSummaryBanner: some View {
    switch currentRoutingDecision {
    case .held(let hold):
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "hand.raised.fill")
            .foregroundStyle(.orange)
          VStack(alignment: .leading, spacing: 2) {
            Text("Import Held for Review")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
            Text(hold.reason.localizedDescription)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer()
        }
        if case .conflictingProfiles = hold.reason {
          targetServerPickerRow(isResolvingConflict: true)
        } else if effectiveExplicitTargetServerID != nil {
          HStack {
            Spacer()
            Button("Reset") {
              selectExplicitTargetServer(nil)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
        }
      }
      .padding(10)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(Color.orange.opacity(0.11))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.orange.opacity(0.3), lineWidth: 0.75)
      )

    case .ready(let plan):
      let labelSupport = targetLabelSupport(for: plan)
      let labelNotice = AddTorrentSheetPolicy.labelPreviewNotice(
        for: labelSupport,
        targetServerName: plan.targetServer.name,
        requestedLabels: plan.labels
      )
      let showDetail =
        plan.matchedProfile != nil || plan.routesAwayFromFallbackServer || plan.category != nil
        || explicitServerOverride != nil || effectiveExplicitTargetServerID != nil
        || labelNotice != nil
      if showDetail {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            Image(
              systemName: plan.routesAwayFromFallbackServer
                ? "arrow.triangle.turn.up.right.circle.fill"
                : "checkmark.shield"
            )
            .font(.system(size: 12))
            .foregroundStyle(plan.routesAwayFromFallbackServer ? Color.accentColor : .secondary)
            Text(plan.reason.localizedSummary)
              .font(.caption.weight(.semibold))
              .foregroundStyle(.primary)
            Spacer()
            if plan.routesAwayFromFallbackServer {
              Text(L10n.string("Routed"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                  Capsule().fill(Color.accentColor.opacity(0.14))
                )
            }
          }
          let destinationText =
            resolvedCurrentDestination.flatMap {
              $0.previewDownloadDir.isEmpty ? nil : $0.previewDownloadDir
            } ?? L10n.string("Server default folder")
          let pausedText =
            plan.paused ? L10n.string("Paused") : L10n.string("Started")
          let effectiveLabels = labelSupport.allowsLabels ? plan.labels : []
          let labelsText =
            effectiveLabels.isEmpty ? L10n.string("None") : effectiveLabels.joined(separator: ", ")
          let effectiveCategory =
            resolvedCurrentDestination?.category
            ?? (plan.targetServer.capabilities.supportsCategories ? plan.category : nil)
          let summaryText: String =
            if let effectiveCategory, !effectiveCategory.isEmpty {
              L10n.format(
                "Server: %@ · Folder: %@ · Category: %@ · Labels: %@ · %@",
                SensitiveTextRedactor.redactSensitiveText(plan.targetServer.name),
                SensitiveTextRedactor.redactSensitiveText(destinationText),
                SensitiveTextRedactor.redactSensitiveText(effectiveCategory),
                SensitiveTextRedactor.redactSensitiveText(labelsText),
                pausedText
              )
            } else {
              L10n.format(
                "Server: %@ · Folder: %@ · Labels: %@ · %@",
                SensitiveTextRedactor.redactSensitiveText(plan.targetServer.name),
                SensitiveTextRedactor.redactSensitiveText(destinationText),
                SensitiveTextRedactor.redactSensitiveText(labelsText),
                pausedText
              )
            }
          Text(summaryText)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(2)
          if let labelNotice {
            labelPreviewNoticeRow(labelNotice)
          }
          if effectiveExplicitTargetServerID != nil {
            Divider()
              .padding(.vertical, 2)
            targetServerPickerRow(isResolvingConflict: false)
          }
        }
        .padding(8)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.accentColor.opacity(0.06))
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
        )
      }
    }
  }

  private func labelPreviewNoticeRow(
    _ notice: AddTorrentSheetPolicy.LabelPreviewNotice
  ) -> some View {
    let iconName: String =
      switch notice {
      case .unverified:
        "exclamationmark.circle.fill"
      case .unsupported:
        "exclamationmark.triangle.fill"
      }
    return HStack(alignment: .top, spacing: 5) {
      Image(systemName: iconName)
        .font(.system(size: 11))
        .foregroundStyle(.orange)
      Text(notice.localizedMessage)
        .font(.caption2)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var multiServerReviewSource: MultiServerImportSource? {
    switch mode {
    case .torrentFile:
      guard let meta = parsedMetadata,
        meta.files.isEmpty || !selectedFileIndices.isEmpty
      else {
        return nil
      }
      return .torrentFile(metadata: meta, selectedFileIndices: selectedFileIndices)
    case .magnetOrURL:
      return MultiServerImportSource.makeMagnet(uri: magnetInput)
    }
  }

  static func isWatchFolderSourceForMultiServerReview(
    source: MultiServerImportSource,
    sourceCameFromWatchFolder: Bool
  ) -> Bool {
    guard sourceCameFromWatchFolder, case .torrentFile = source else {
      return false
    }
    return true
  }

  static func multiServerPausedHandoff(
    explicitPausedOverride: Bool?,
    defaultPaused: Bool
  ) -> (defaultPaused: Bool, explicitPaused: Bool?) {
    (defaultPaused: defaultPaused, explicitPaused: explicitPausedOverride)
  }

  private func openMultiServerReview() {
    guard let source = multiServerReviewSource else { return }
    let pausedHandoff = Self.multiServerPausedHandoff(
      explicitPausedOverride: explicitPausedOverride,
      defaultPaused: startPaused
    )
    let initialLabels = TorrentLabelUtility.parseInput(labelsInput)
    let initialCategory = TorrentCategoryUtility.normalizeName(
      currentCategoryControls.selectedCategory
    )
    let initialDownloadDir = downloadDirState.explicitInput
    let fromWatchFolder = Self.isWatchFolderSourceForMultiServerReview(
      source: source,
      sourceCameFromWatchFolder: sourceCameFromWatchFolder
    )
    let watchFolderSourceSignature = fromWatchFolder ? parsedSourceSignature : nil
    appState.openMultiServerImportReview(
      source: source,
      initialPaused: pausedHandoff.defaultPaused,
      initialPausedOverride: pausedHandoff.explicitPaused,
      initialDownloadDir: initialDownloadDir,
      initialCategory: initialCategory,
      initialLabels: initialLabels,
      transitionFromAddSheet: true,
      fromWatchFolder: fromWatchFolder,
      watchFolderSourceSignature: watchFolderSourceSignature
    )
  }

  private var canSubmit: Bool {
    guard currentRoutingDecision.isReady else { return false }
    switch mode {
    case .torrentFile:
      guard let meta = parsedMetadata else { return false }
      return meta.files.isEmpty || !selectedFileIndices.isEmpty
    case .magnetOrURL:
      return !magnetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  private var selectedTotalSize: Int64 {
    guard let meta = parsedMetadata else { return 0 }
    guard !meta.files.isEmpty else { return meta.totalSize }
    return cachedSelectedTotalSize
  }

  private var unwantedFileIndices: [Int] {
    guard let meta = parsedMetadata, !meta.files.isEmpty else { return [] }
    return TorrentFileTreeBuilder.unwantedFileIndices(
      for: meta.files,
      selectedIndices: selectedFileIndices
    )
  }

  private func rebuildTreeStructureCache() {
    cachedAllDirectoryIDs = TorrentFileTreeBuilder.allDirectoryIDs(in: fileTreeNodes)
    rebuildDisplayedTreeCache()
  }

  private func rebuildDisplayedTreeCache() {
    let trimmedQuery = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let isFiltering = !trimmedQuery.isEmpty
    cachedDisplayedNodes =
      isFiltering
      ? TorrentFileTreeBuilder.filterTree(fileTreeNodes, query: trimmedQuery)
      : fileTreeNodes
    cachedMatchingIndices = TorrentFileTreeBuilder.fileIndices(in: cachedDisplayedNodes)
    rebuildVisibleRowsCache()
    rebuildSelectionSummaryCache()
  }

  private func rebuildVisibleRowsCache() {
    let isFiltering = !fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    cachedEffectiveExpandedIDs =
      isFiltering
      ? TorrentFileTreeBuilder.allDirectoryIDs(in: cachedDisplayedNodes)
      : expandedDirectoryIDs
    cachedVisibleRows = TorrentFileTreeBuilder.flattenedVisibleRows(
      from: cachedDisplayedNodes,
      expandedDirectoryIDs: cachedEffectiveExpandedIDs
    )
  }

  private func rebuildSelectionSummaryCache() {
    cachedSelectionSummary = TorrentFileTreeBuilder.selectionSummary(
      for: cachedDisplayedNodes,
      selectedIndices: selectedFileIndices,
      fileSizesByIndex: fileSizesByIndex
    )
    let matchingIndexSet = Set(cachedMatchingIndices)
    cachedMatchingSelectedCount = selectedFileIndices.intersection(matchingIndexSet).count
    if let meta = parsedMetadata, !meta.files.isEmpty {
      cachedSelectedTotalSize = TorrentFileTreeBuilder.selectedSizeBytes(
        for: meta.files,
        selectedIndices: selectedFileIndices
      )
    } else {
      cachedSelectedTotalSize = parsedMetadata?.totalSize ?? 0
    }
  }

  private func fileSelectionSection(for meta: TorrentFileMetadata) -> some View {
    let allSelected = selectedFileIndices.count == meta.files.count
    let noneSelected = selectedFileIndices.isEmpty
    let selectedBytes = selectedTotalSize
    let trimmedQuery = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let isFiltering = !trimmedQuery.isEmpty
    let displayedNodes = cachedDisplayedNodes
    let allDirIDs = cachedAllDirectoryIDs
    let effectiveExpandedIDs = cachedEffectiveExpandedIDs
    let visibleRows = cachedVisibleRows
    let matchingIndices = cachedMatchingIndices
    let matchingSelectedCount = cachedMatchingSelectedCount
    let selectionSummary = cachedSelectionSummary

    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Button {
          withAnimation(MotionPolicy.disclosureAnimation(reduceMotion: reduceMotion)) {
            isFileListExpanded.toggle()
          }
        } label: {
          HStack(spacing: 5) {
            Image(systemName: isFileListExpanded ? "chevron.down" : "chevron.right")
              .font(.system(size: 10, weight: .semibold))
              .frame(width: 12)
            Text(L10n.format("Files (%lld/%lld)", selectedFileIndices.count, meta.files.count))
              .font(.caption.weight(.semibold))
          }
          .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .accessibilityValue(
          isFileListExpanded ? L10n.string("Expanded") : L10n.string("Collapsed")
        )

        Spacer()

        Text(
          allSelected
            ? Formatters.bytes(selectedBytes)
            : "\(Formatters.bytes(selectedBytes)) / \(Formatters.bytes(meta.totalSize))"
        )
        .font(.caption2.monospacedDigit())
        .foregroundStyle(noneSelected ? Color.orange : Color.secondary)

        if isFiltering {
          Button("Select Matching") {
            selectedFileIndices.formUnion(matchingIndices)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(matchingIndices.isEmpty || matchingSelectedCount == matchingIndices.count)

          Button("Deselect Matching") {
            selectedFileIndices.subtract(matchingIndices)
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(matchingSelectedCount == 0)
        } else {
          Button("Select All") {
            selectedFileIndices = Set(meta.files.map(\.index))
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(allSelected)

          Button("Deselect All") {
            selectedFileIndices = []
          }
          .buttonStyle(.bordered)
          .controlSize(.mini)
          .disabled(noneSelected)
        }
      }

      if isFileListExpanded {
        HStack(spacing: 6) {
          HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
            TextField("Filter files...", text: $fileSearchQuery)
              .textFieldStyle(.plain)
              .font(.caption)
            if !fileSearchQuery.isEmpty {
              Button {
                fileSearchQuery = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 10.5))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .help("Clear")
            }
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 3.5)
          .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .fill(Color(nsColor: .textBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
          )

          if isFiltering {
            Text(L10n.format("%lld of %lld files", matchingIndices.count, meta.files.count))
              .font(.caption2.monospacedDigit())
              .foregroundStyle(.secondary)
          }

          if !allDirIDs.isEmpty && !isFiltering {
            Button("Expand All") {
              expandedDirectoryIDs = allDirIDs
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(allDirIDs.isSubset(of: expandedDirectoryIDs))

            Button("Collapse All") {
              expandedDirectoryIDs.removeAll()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(expandedDirectoryIDs.isEmpty)
          }
        }

        if displayedNodes.isEmpty {
          HStack(spacing: 6) {
            Text(L10n.format("No files matching \"%@\"", trimmedQuery))
              .font(.caption)
              .foregroundStyle(.secondary)
            Button("Clear") {
              fileSearchQuery = ""
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
          }
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(14)
          .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(Color(nsColor: .textBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
          )
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
              ForEach(visibleRows) { row in
                let metrics =
                  selectionSummary.metricsByNodeID[row.node.id]
                  ?? TorrentFileNodeSelectionMetrics(
                    state: .none,
                    selectedFileCount: 0,
                    selectedBytes: 0
                  )
                TorrentFileTreeNodeRows(
                  node: row.node,
                  depth: row.depth,
                  isExpandedOverride: effectiveExpandedIDs.contains(row.node.id),
                  isFilterActive: isFiltering,
                  selectionMetrics: metrics,
                  selectedFileIndices: $selectedFileIndices,
                  expandedDirectoryIDs: $expandedDirectoryIDs
                )
              }
            }
            .padding(6)
          }
          .frame(maxHeight: 200)
          .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .fill(Color(nsColor: .textBackgroundColor))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
          )
        }
      }

      if noneSelected {
        HStack(spacing: 5) {
          Image(systemName: "exclamationmark.circle.fill")
            .foregroundStyle(.orange)
          Text("Select at least one file to add this torrent.")
            .font(.caption2)
            .foregroundStyle(.orange)
        }
      }
    }
  }

  private var effectiveDownloadDir: String {
    resolvedCurrentDestination?.previewDownloadDir ?? ""
  }

  private var activeDirectoryTarget: AddTorrentSheetPolicy.DirectoryTarget {
    AddTorrentSheetPolicy.DirectoryTarget(effectiveTargetServer)
  }

  private var freeSpaceQueryKey: FreeSpaceQueryKey {
    FreeSpaceQueryKey(
      target: directoryTarget,
      isConnected: isRoutedAwayFromSelectedServer ? true : appState.connectionState.isConnected,
      path: effectiveDownloadDir
    )
  }

  private var insufficientSpaceWarning: (required: Int64, available: Int64, shortfall: Int64)? {
    guard mode == .torrentFile,
      parsedMetadata != nil,
      case .loaded(let space) = freeSpaceState
    else {
      return nil
    }
    return AddTorrentSheetPolicy.insufficientSpaceWarning(
      requiredBytes: selectedTotalSize,
      freeSpace: space
    )
  }

  @ViewBuilder
  private var freeSpaceBadge: some View {
    switch freeSpaceState {
    case .idle:
      EmptyView()
    case .checking:
      HStack(spacing: 4) {
        ProgressView()
          .controlSize(.mini)
        Text("Checking space…")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    case .loaded(let space):
      let isInsufficient = insufficientSpaceWarning != nil
      HStack(spacing: 4) {
        Image(systemName: isInsufficient ? "exclamationmark.triangle.fill" : "internaldrive")
          .font(.system(size: 10))
        Text(L10n.format("%@ available", Formatters.bytes(space.sizeBytes)))
          .font(.caption.weight(.medium).monospacedDigit())
      }
      .foregroundStyle(isInsufficient ? Color.orange : Color.secondary)
      .help(freeSpaceTooltip(for: space))
    case .unavailable(let detail):
      HStack(spacing: 4) {
        Image(systemName: "internaldrive")
          .font(.system(size: 10))
        Text("Space unknown")
          .font(.caption2)
      }
      .foregroundStyle(.tertiary)
      .help(L10n.format("Could not query free disk space for %@: %@", effectiveDownloadDir, detail))
    }
  }

  private func freeSpaceTooltip(for space: FreeSpaceResult) -> String {
    if let total = space.totalSize {
      return L10n.format(
        "%@ free of %@ on %@",
        Formatters.bytes(space.sizeBytes),
        Formatters.bytes(total),
        space.path
      )
    }
    return L10n.format("%@ available on %@", Formatters.bytes(space.sizeBytes), space.path)
  }

  @ViewBuilder
  private func crossSeedMatchBanner(candidates: [CrossSeedCandidate]) -> some View {
    let actionKey = crossSeedTargetKey
    if let candidate = AddTorrentSheetPolicy.resolveCrossSeedCandidate(
      selectedTorrentID: crossSeedCache.selectedCandidateID,
      candidates: candidates
    ) {
      let hostText = candidate.primaryTrackerHost ?? L10n.string("Unknown")
      let statusText =
        candidate.isCompleted
        ? L10n.string("Seeding / Complete")
        : L10n.format("%.0f%% complete", candidate.percentDone * 100)

      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "arrow.triangle.branch")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.accentColor)

          VStack(alignment: .leading, spacing: 2) {
            Text("Possible Cross-Seed Match")
              .font(.caption.weight(.semibold))
              .foregroundStyle(Color.accentColor)
            Text(L10n.format("Matches existing torrent (%@ · %@)", hostText, statusText))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
        }

        if candidates.count > 1 {
          Picker(
            "Matching Folder",
            selection: Binding(
              get: { candidate.torrentID },
              set: { crossSeedCache.selectCandidate($0, for: actionKey) }
            )
          ) {
            ForEach(candidates, id: \.torrentID) { item in
              let itemHost = item.primaryTrackerHost ?? L10n.string("Unknown")
              Text("\(itemHost) — \(item.downloadDir)")
                .tag(item.torrentID)
            }
          }
          .pickerStyle(.menu)
          .font(.caption)
        }

        Text(candidate.downloadDir)
          .font(.system(size: 11.5, design: .monospaced))
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .textSelection(.enabled)

        HStack(spacing: 8) {
          Spacer()
          Button("Use Folder") {
            let liveKey = crossSeedTargetKey
            guard
              let chosenCandidate = crossSeedCache.validatedCandidate(
                id: candidate.torrentID,
                for: liveKey
              ),
              let expectedTarget = liveKey.target
            else {
              crossSeedCache.invalidate()
              errorMessage = TransmissionRPCError.profileChanged.localizedDescription
              return
            }
            downloadDirState.setUserSelection(
              chosenCandidate.downloadDir,
              target: expectedTarget
            )
            startPaused = true
            errorMessage = nil
          }
          .buttonStyle(.bordered)
          .controlSize(.small)

          Button("Use Existing Folder & Add Paused") {
            let liveKey = crossSeedTargetKey
            guard
              let chosenCandidate = crossSeedCache.validatedCandidate(
                id: candidate.torrentID,
                for: liveKey
              )
            else {
              crossSeedCache.invalidate()
              errorMessage = TransmissionRPCError.profileChanged.localizedDescription
              return
            }
            let chosenDir = chosenCandidate.downloadDir
            Task {
              await submit(
                downloadDirOverride: chosenDir,
                pausedOverride: true,
                autoManagedOverride: false,
                expectedCrossSeedKey: liveKey
              )
            }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(!canSubmit || isSubmitting || isParsingTorrentFile)
        }
      }
      .padding(10)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(Color.accentColor.opacity(0.08))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
      )
    }
  }

  private func fetchTargetCategories(for key: CategoryFetchKey) async {
    guard !Task.isCancelled else { return }
    guard let target = key.target,
      target.supportsCategories,
      key.isAddressable,
      !key.isSelectedProfile
    else {
      targetCategoriesState.reset(to: nil)
      return
    }

    let loadToken = targetCategoriesState.beginLoad(for: target)
    do {
      let fetched = try await appState.fetchCategories(for: target)
      guard !Task.isCancelled,
        targetCategoryTarget == target,
        appState.canAddressCategories(for: target)
      else {
        return
      }
      guard
        targetCategoriesState.finishLoad(
          for: target,
          categories: fetched,
          generation: loadToken
        )
      else {
        return
      }
      if selectedCategoryTarget == target,
        !selectedCategory.isEmpty,
        !fetched.contains(where: { $0.name == selectedCategory })
      {
        selectedCategory = ""
      }
    } catch {
      guard !Task.isCancelled, targetCategoryTarget == target else { return }
      if AppState.isCancellationOrProfileChange(error) {
        if targetCategoriesState.generation == loadToken {
          targetCategoriesState.reset(to: nil)
        }
        return
      }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      targetCategoriesState.failLoad(
        for: target,
        message: L10n.format("Could not load categories: %@", redacted),
        generation: loadToken
      )
    }
  }

  private func queryFreeSpace(for key: FreeSpaceQueryKey) async {
    guard !Task.isCancelled, key.target == activeDirectoryTarget else { return }
    guard key.isConnected, !key.path.isEmpty else {
      freeSpaceState = .idle
      return
    }

    let shouldDebounce = hasCompletedInitialSpaceProbe
    hasCompletedInitialSpaceProbe = true

    if shouldDebounce {
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled else { return }
    }

    // Settings can repoint the same profile while the sheet is open or a probe is delayed.
    guard key.target == activeDirectoryTarget, key == freeSpaceQueryKey else { return }
    freeSpaceState = .checking

    let targetServer = effectiveTargetServer
    do {
      let result = try await appState.getFreeSpace(for: targetServer, path: key.path)
      guard !Task.isCancelled else { return }
      if result.hasKnownFreeSpace {
        freeSpaceState = .loaded(result)
      } else {
        freeSpaceState = .unavailable(
          L10n.format("Daemon reported unknown free space for %@.", key.path)
        )
      }
    } catch {
      guard !Task.isCancelled else { return }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      freeSpaceState = .unavailable(SensitiveTextRedactor.redactSensitiveText(detail))
    }
  }

  private func initializeFromPendingState() {
    if let pendingFile = appState.pendingTorrentFileURL {
      mode = .torrentFile
      loadTorrentFile(url: pendingFile, fromWatchFolder: appState.pendingTorrentFromWatchFolder)
    } else if let prefill = appState.pendingAddTorrentPrefill {
      applyURLPrefill(prefill)
      return
    } else if let pendingMagnet = appState.pendingMagnetURL, !pendingMagnet.isEmpty {
      mode = .magnetOrURL
      magnetInput = pendingMagnet
      rebuildCrossSeedCandidatesCache()
    } else if let clipboard = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      clipboard.lowercased().hasPrefix("magnet:?")
    {
      magnetInput = clipboard
    }

    if downloadDirState.text.isEmpty {
      let defaultDir = initialAutoFillDownloadDir()
      downloadDirState.setAutoFilled(defaultDir)
    }
  }

  private func applyURLPrefill(_ prefill: AddTorrentURLPrefill) {
    torrentParseTask?.cancel()
    torrentParseTask = nil
    torrentParseGeneration += 1
    isParsingTorrentFile = false
    sourceCameFromWatchFolder = false
    parsedSourceSignature = nil
    mode = .magnetOrURL
    magnetInput = prefill.sourceURL ?? ""
    let nextLabels = AddTorrentSheetPolicy.prefillLabels(from: prefill)
    labelsInput = nextLabels.joined(separator: ", ")
    let nextPaused = prefill.startPaused ?? false
    startPaused = nextPaused
    let hadExplicitTarget = explicitTargetChoice != nil
    explicitServerOverride = prefill.server
    explicitTargetChoice = nil
    if hadExplicitTarget {
      directoryTarget = nil
    }
    explicitCategoryOverride = prefill.category
    explicitPausedOverride = prefill.startPaused
    prefillOverrideBinding = AddTorrentSheetPolicy.PrefillOverrideBinding(
      source: prefill.sourceURL,
      ownsPausedState: prefill.startPaused != nil
    )
    let prefillTargetPlan = routingDecision(
      entryPoint: .browserHandoff,
      explicitDownloadDir: nil,
      explicitServerQuery: prefill.server,
      explicitCategory: prefill.category,
      explicitLabels: nextLabels,
      explicitPaused: prefill.startPaused,
      defaultPaused: nextPaused
    ).plan
    let prefillControls = categoryControls(for: prefillTargetPlan)
    let prefillSessionDownloadDir =
      (prefillTargetPlan?.routesAwayFromFallbackServer == false)
      ? appState.sessionConfig?.downloadDir : nil
    AddTorrentSheetPolicy.applyPrefillDownloadDir(
      prefill.downloadDir,
      targetPlan: prefillTargetPlan,
      availableCategories: prefillControls.categories,
      sessionDownloadDir: prefillSessionDownloadDir,
      to: &downloadDirState,
      categoriesMatchTarget: prefillControls.categoriesMatchTarget
    )
    errorMessage = nil
    rebuildCrossSeedCandidatesCache()
  }

  private func chooseTorrentFile() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.prompt = L10n.string("Select Torrent")
    if let torrentType = UTType(filenameExtension: "torrent") {
      panel.allowedContentTypes = [torrentType]
    }

    if panel.runModal() == .OK, let url = panel.url {
      clearPrefillOverrides()
      loadTorrentFile(url: url, fromWatchFolder: false)
    }
  }

  private func chooseDownloadDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = L10n.string("Choose Folder")
    if let directoryURL = LocalFilePathResolver.expandedLocalDirectoryURL(downloadDirState.text) {
      panel.directoryURL = directoryURL
    }

    if panel.runModal() == .OK, let url = panel.url {
      downloadDirState.setUserSelection(url.path, target: observedRoutingTarget)
    }
  }

  private func loadTorrentFile(url: URL, fromWatchFolder: Bool = false) {
    errorMessage = nil
    torrentParseTask?.cancel()
    torrentParseGeneration += 1
    let generation = torrentParseGeneration
    isParsingTorrentFile = true
    parsedSourceSignature = nil
    clearExplicitTargetServer()

    torrentParseTask = Task {
      do {
        let bundle = try await ParsedTorrentFileLoader.load(url: url)
        guard !Task.isCancelled, generation == torrentParseGeneration else { return }
        parsedMetadata = bundle.metadata
        crossSeedCache.invalidate()
        sourceCameFromWatchFolder = fromWatchFolder
        parsedSourceSignature = fromWatchFolder ? bundle.sourceSignature : nil
        selectedFileIndices = bundle.selectedFileIndices
        fileSizesByIndex = bundle.fileSizesByIndex
        fileTreeNodes = bundle.fileTreeNodes
        expandedDirectoryIDs = bundle.expandedDirectoryIDs
        fileSearchQuery = ""
        isFileListExpanded = bundle.metadata.files.count > 1
        isParsingTorrentFile = false
        clearExplicitTargetServerIfSourceChanged()
        rebuildTreeStructureCache()
        rebuildCrossSeedCandidatesCache()
      } catch {
        guard !Task.isCancelled, generation == torrentParseGeneration else { return }
        parsedMetadata = nil
        crossSeedCache.invalidate()
        sourceCameFromWatchFolder = false
        parsedSourceSignature = nil
        selectedFileIndices = []
        fileSizesByIndex = [:]
        fileTreeNodes = []
        expandedDirectoryIDs = []
        fileSearchQuery = ""
        isFileListExpanded = false
        isParsingTorrentFile = false
        clearExplicitTargetServerIfSourceChanged()
        rebuildTreeStructureCache()
        rebuildCrossSeedCandidatesCache()
        errorMessage = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      }
    }
  }

  private func submit(
    downloadDirOverride: String? = nil,
    pausedOverride: Bool? = nil,
    autoManagedOverride: Bool? = nil,
    expectedCrossSeedKey: AddTorrentSheetPolicy.CrossSeedTargetKey? = nil
  ) async {
    guard !isSubmitting else { return }
    errorMessage = nil
    let decision = currentRoutingDecision
    let basePlan: ImportRoutingPlan
    switch decision {
    case .held(let hold):
      if expectedCrossSeedKey != nil {
        crossSeedCache.invalidate()
      }
      errorMessage = hold.reason.localizedDescription
      return
    case .ready(let plan):
      basePlan = plan
    }

    let controls = categoryControls(for: basePlan)
    let targetSessionDir =
      basePlan.routesAwayFromFallbackServer ? nil : appState.sessionConfig?.downloadDir
    if let expectedCrossSeedKey {
      guard
        AddTorrentSheetPolicy.isCrossSeedSubmissionAllowed(
          expectedKey: expectedCrossSeedKey,
          basePlan: basePlan,
          selectedProfile: appState.selectedProfile,
          connectionEpoch: appState.connectionEpoch
        )
      else {
        crossSeedCache.invalidate()
        AddTorrentSheetPolicy.resetStaleCrossSeedDownloadDirIfNeeded(
          staleDir: downloadDirOverride,
          basePlan: basePlan,
          availableCategories: controls.categories,
          sessionDownloadDir: targetSessionDir,
          categoriesMatchTarget: controls.categoriesMatchTarget,
          to: &downloadDirState
        )
        errorMessage = TransmissionRPCError.profileChanged.localizedDescription
        return
      }
      if let downloadDirOverride {
        downloadDirState.setUserSelection(downloadDirOverride, target: expectedCrossSeedKey.target)
      }
      startPaused = true
    }

    let explicitInputDir = explicitInputDownloadDir(override: downloadDirOverride)
    let validatedExplicitDir: String?
    if let explicitInputDir {
      guard let safeDir = ImportRoutingResolver.validatePathSafety(explicitInputDir) else {
        errorMessage =
          ImportRoutingHoldReason.unsafeDestination(path: explicitInputDir)
          .localizedDescription
        return
      }
      validatedExplicitDir = safeDir
    } else {
      validatedExplicitDir = nil
    }
    let submission = AddTorrentSheetPolicy.makeSubmission(
      basePlan: basePlan,
      validatedExplicitDir: validatedExplicitDir,
      labelsInput: labelsInput,
      selectedCategory: controls.selectedCategory,
      autoManagedSelection: controls.autoManagedSelection,
      pausedOverride: pausedOverride,
      explicitPausedOverride: explicitPausedOverride,
      autoManagedOverride: autoManagedOverride,
      availableCategories: controls.categories,
      sessionDownloadDir: targetSessionDir,
      categoriesMatchTarget: controls.categoriesMatchTarget,
      targetSupportsLabels: targetSupportsLabels(for: basePlan)
    )
    let finalPlan = submission.plan
    let chosenAutoManaged = submission.autoManaged

    isSubmitting = true
    defer { isSubmitting = false }

    do {
      switch mode {
      case .torrentFile:
        guard let meta = parsedMetadata else { return }
        _ = try await appState.addTorrentRouted(
          plan: finalPlan,
          metainfoBase64: meta.metainfoBase64,
          autoManaged: chosenAutoManaged,
          filesUnwanted: unwantedFileIndices
        )
        appState.finishWatchFolderSheetAdd(
          for: meta.sourceURL,
          fromWatchFolder: sourceCameFromWatchFolder,
          expectedSignature: parsedSourceSignature
        )
      case .magnetOrURL:
        let input = magnetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        _ = try await appState.addTorrentRouted(
          plan: finalPlan,
          filenameOrMagnet: input,
          autoManaged: chosenAutoManaged
        )
      }
      clearPendingAndDismiss()
    } catch {
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      errorMessage = SensitiveTextRedactor.redactSensitiveText(rawMessage)
    }
  }

  private func clearPendingAndDismiss() {
    appState.pendingTorrentFileURL = nil
    appState.pendingMagnetURL = nil
    appState.pendingAddTorrentPrefill = nil
    appState.pendingTorrentFromWatchFolder = false
    dismiss()
  }

  private func handleLocalFileDrop(providers: [NSItemProvider]) -> Bool {
    let matching = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard !matching.isEmpty else { return false }

    Task { @MainActor in
      let urls = await DroppedTorrentFileLoader.loadTorrentURLs(from: matching)
      guard let first = urls.first else { return }
      if appState.pendingTorrentFileURL == first {
        loadTorrentFile(url: first, fromWatchFolder: false)
      } else {
        appState.openAddTorrentSheet(fileURL: first, fromWatchFolder: false)
      }
      let remaining = Array(urls.dropFirst())
      if !remaining.isEmpty {
        _ = appState.handleDroppedFileURLs(remaining)
      }
    }
    return true
  }
}

private struct TorrentFileTreeNodeRows: View {
  let node: TorrentFileTreeNode
  let depth: Int
  let isExpandedOverride: Bool
  let isFilterActive: Bool
  let selectionMetrics: TorrentFileNodeSelectionMetrics
  @Binding var selectedFileIndices: Set<Int>
  @Binding var expandedDirectoryIDs: Set<String>

  var body: some View {
    let selectionState = selectionMetrics.state
    let isExpanded = isExpandedOverride

    HStack(spacing: 6) {
      if node.isDirectory {
        Button {
          guard !isFilterActive else { return }
          if isExpanded {
            expandedDirectoryIDs.remove(node.id)
          } else {
            expandedDirectoryIDs.insert(node.id)
          }
        } label: {
          Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 12, height: 14)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          isExpanded
            ? L10n.format("Collapse %@", node.name)
            : L10n.format("Expand %@", node.name)
        )
      } else {
        Spacer()
          .frame(width: 12)
      }

      Button {
        selectedFileIndices = TorrentFileTreeBuilder.toggling(
          node: node,
          in: selectedFileIndices
        )
      } label: {
        Image(systemName: checkboxSymbol(for: selectionState))
          .font(.system(size: 13))
          .foregroundStyle(selectionState == .none ? Color.secondary : Color.accentColor)
      }
      .buttonStyle(.plain)
      .accessibilityLabel(node.name)
      .accessibilityValue(
        selectionState == .all
          ? L10n.string("Selected")
          : (selectionState == .some
            ? L10n.string("Partially selected") : L10n.string("Unselected"))
      )

      Image(systemName: node.isDirectory ? "folder.fill" : "doc")
        .font(.system(size: 11))
        .foregroundStyle(node.isDirectory ? Color.accentColor.opacity(0.85) : .secondary)

      Text(node.name)
        .font(.system(size: 11.5, weight: node.isDirectory ? .medium : .regular))
        .foregroundStyle(selectionState == .none ? .secondary : .primary)
        .lineLimit(1)
        .truncationMode(.middle)

      Spacer(minLength: 8)

      Text(sizeText(for: selectionState))
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
    .padding(.leading, CGFloat(depth) * 16)
    .padding(.vertical, 2)
    .padding(.horizontal, 4)
  }

  private func checkboxSymbol(for state: TorrentFileSelectionState) -> String {
    switch state {
    case .all: return "checkmark.square.fill"
    case .some: return "minus.square.fill"
    case .none: return "square"
    }
  }

  private func sizeText(for state: TorrentFileSelectionState) -> String {
    guard node.isDirectory, state == .some else {
      return Formatters.bytes(node.sizeBytes)
    }
    return
      "\(Formatters.bytes(selectionMetrics.selectedBytes)) / \(Formatters.bytes(node.sizeBytes))"
  }
}
