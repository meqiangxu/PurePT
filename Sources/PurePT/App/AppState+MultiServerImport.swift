import Foundation
import PurePTCore

extension AppState {
  // MARK: - Multi-Server Import Review (#340)

  var isMultiServerImportSheetPresented: Bool {
    get { fleetBridge.isMultiServerImportSheetPresented }
    set { fleetBridge.isMultiServerImportSheetPresented = newValue }
  }

  var multiServerImportSource: MultiServerImportSource? {
    fleetBridge.multiServerImportSource
  }

  var multiServerImportDrafts: [MultiServerImportTargetDraft] {
    fleetBridge.multiServerImportDrafts
  }

  var multiServerImportPlan: MultiServerImportReviewPlan? {
    fleetBridge.multiServerImportPlan
  }

  var multiServerImportResult: MultiServerImportExecutionResult? {
    fleetBridge.multiServerImportResult
  }

  var isMultiServerImportProbing: Bool {
    fleetBridge.isMultiServerImportProbing
  }

  var isMultiServerImportExecuting: Bool {
    fleetBridge.isMultiServerImportExecuting
  }

  /// Opens the explicit interactive multi-server review sheet without switching active server.
  func openMultiServerImportReview(
    source: MultiServerImportSource,
    initialServerIDs: [UUID]? = nil,
    initialPaused: Bool = false,
    initialDownloadDir: String? = nil,
    initialCategory: String? = nil,
    initialLabels: [String] = [],
    transitionFromAddSheet: Bool = false,
    fromWatchFolder: Bool = false
  ) {
    guard !fleetBridge.isMultiServerImportExecuting else {
      showNotice(L10n.string("A multi-server import is already running."), style: .warning)
      return
    }
    let orderedIDs = initialServerIDs ?? defaultMultiServerImportSelectionOrder()
    var seen = Set<UUID>()
    let uniqueSelectedIDs = orderedIDs.filter { id in
      seen.insert(id).inserted && profilesByID[id] != nil
    }
    let includedSet = Set(uniqueSelectedIDs)
    var drafts: [MultiServerImportTargetDraft] = []
    drafts.reserveCapacity(profiles.count)
    for id in uniqueSelectedIDs {
      drafts.append(MultiServerImportTargetDraft(serverID: id, isIncluded: true))
    }
    for profile in profiles where !includedSet.contains(profile.id) {
      drafts.append(MultiServerImportTargetDraft(serverID: profile.id, isIncluded: false))
    }

    fleetBridge.multiServerImportSource = source
    watchFolder.pendingMultiServerWatchFolderSourceURL = Self.watchFolderSourceURL(
      for: source,
      fromWatchFolder: fromWatchFolder
    )
    watchFolder.lastMultiServerWatchFolderCleanupTask = nil
    fleetBridge.multiServerImportDrafts = drafts
    fleetBridge.multiServerImportProbes = [:]
    fleetBridge.multiServerImportResult = nil
    fleetBridge.multiServerImportConfig = MultiServerImportConfig(
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: true,
      trackerProfiles: trackerProfiles,
      trackerProfilesUnreadable: trackerProfilesUnreadable,
      hitAndRunPolicy: hitAndRunPolicy,
      defaultPaused: initialPaused,
      defaultDownloadDir: initialDownloadDir,
      defaultCategory: initialCategory,
      defaultLabels: initialLabels,
      requestTimeout: FleetMonitor.defaultRequestTimeout
    )
    rebuildMultiServerImportPlan()

    if transitionFromAddSheet && isAddTorrentSheetPresented {
      pendingMainWindowSheet = .multiServerImportReview
      isAddTorrentSheetPresented = false
    } else if !isAnyModalSheetPresented || fleetBridge.isMultiServerImportSheetPresented {
      fleetBridge.isMultiServerImportSheetPresented = true
      requestMainWindowFocus()
    }

    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    let initialProbeGen = fleetBridge.multiServerImportProbeGeneration
    fleetBridge.isMultiServerImportProbing = true
    fleetBridge.multiServerImportProbeTask = Task { @MainActor [weak self] in
      await self?.runMultiServerImportProbes(probeGen: initialProbeGen, forceLiveRefresh: false)
    }
  }

  /// Refreshes independent preflight probes (session, PT Safe Mode, space, duplicates, identity).
  func refreshMultiServerImportProbes() async {
    guard fleetBridge.multiServerImportSource != nil,
      !fleetBridge.isMultiServerImportExecuting
    else {
      return
    }

    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    let probeGen = fleetBridge.multiServerImportProbeGeneration
    fleetBridge.isMultiServerImportProbing = true

    let task = Task<Void, Never> { @MainActor [weak self] in
      await self?.runMultiServerImportProbes(probeGen: probeGen, forceLiveRefresh: true)
    }
    fleetBridge.multiServerImportProbeTask = task
    await task.value
  }

  private func runMultiServerImportProbes(probeGen: UInt64, forceLiveRefresh: Bool) async {
    defer {
      if fleetBridge.multiServerImportProbeGeneration == probeGen {
        fleetBridge.isMultiServerImportProbing = false
        fleetBridge.multiServerImportProbeTask = nil
      }
    }

    guard !Task.isCancelled,
      fleetBridge.multiServerImportProbeGeneration == probeGen,
      let source = fleetBridge.multiServerImportSource,
      !fleetBridge.isMultiServerImportExecuting
    else {
      return
    }

    syncFleetConnectionGenerations()

    let includedIDs = fleetBridge.multiServerImportDrafts
      .filter(\.isIncluded)
      .map(\.serverID)
    let draftsSnapshot = fleetBridge.multiServerImportDrafts
    let configSnapshot = currentMultiServerImportConfig()
    let profilesSnapshot = profiles
    let heldIDs = Set(profilesSnapshot.filter { isServerHeldForRouting($0.id) }.map(\.id))
    let baselines = serverIdentitiesByProfileID
    let selectedID = selectedProfileID
    let selectedSession = forceLiveRefresh ? nil : sessionConfig
    let selectedConnected = connectionState.isConnected
    let selectedTorrents = forceLiveRefresh ? nil : torrents
    let selectedStats = forceLiveRefresh ? nil : sessionStats
    let selectedClient = client

    var newProbes: [UUID: MultiServerImportServerProbe] = [:]
    for profile in profilesSnapshot {
      let generation = fleetConnectionGeneration(for: profile.id)
      if !includedIDs.contains(profile.id) {
        newProbes[profile.id] = MultiServerImportServerProbe(
          profile: profile,
          connectionGeneration: generation,
          isAvailable: true,
          isHeld: heldIDs.contains(profile.id),
          baselineIdentity: baselines[profile.id]
        )
        continue
      }

      guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
        return
      }

      let draft = draftsSnapshot.first { $0.serverID == profile.id }
      let explicitDir =
        draft?.downloadDirOverride.flatMap(Self.nonBlankTrimmed)
        ?? configSnapshot.defaultDownloadDir.flatMap(Self.nonBlankTrimmed)
      let routedDecision = ImportRoutingResolver.resolve(
        ImportRoutingRequest(
          entryPoint: .interactiveSheet,
          trackerInputs: source.trackerInputs,
          explicitServerID: profile.id,
          explicitDownloadDir: explicitDir,
          enableTrackerProfileRouting: !configSnapshot.trackerProfilesUnreadable,
          fallbackServer: profile,
          servers: profilesSnapshot,
          trackerProfiles: configSnapshot.trackerProfiles,
          trackerProfilesUnreadable: configSnapshot.trackerProfilesUnreadable,
          hitAndRunPolicy: configSnapshot.hitAndRunPolicy,
          heldServerIDs: heldIDs
        )
      )
      let requestedDir = routedDecision.plan?.downloadDir ?? explicitDir
      let isHeld = heldIDs.contains(profile.id)
      if isHeld {
        newProbes[profile.id] = MultiServerImportServerProbe(
          profile: profile,
          connectionGeneration: generation,
          isAvailable: false,
          unavailableReason: L10n.string("Server is held for restore review or credentials."),
          isHeld: true,
          baselineIdentity: baselines[profile.id]
        )
        continue
      }

      let isSelected = profile.id == selectedID
      let effectiveProfile = effectiveConnectionProfile(for: profile)
      let backend: any TorrentBackend =
        isSelected ? selectedClient : makeBackend(for: effectiveProfile)
      let probe = await Self.probeSingleServer(
        profile: profile,
        generation: generation,
        backend: backend,
        source: source,
        requestedDir: requestedDir,
        baselineIdentity: baselines[profile.id],
        cachedSelectedSession: (isSelected && selectedConnected) ? selectedSession : nil,
        cachedSelectedStats: (isSelected && selectedConnected) ? selectedStats : nil,
        cachedSelectedTorrents: (isSelected && selectedConnected) ? selectedTorrents : nil
      )
      guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
        return
      }
      newProbes[profile.id] = probe
    }

    guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
      return
    }
    fleetBridge.multiServerImportProbes = newProbes
    rebuildMultiServerImportPlan()
  }

  /// Toggles whether a server profile is included in the active multi-server import review.
  func setMultiServerImportIncluded(_ included: Bool, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    fleetBridge.multiServerImportDrafts[index].isIncluded = included
    fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = []
    rebuildMultiServerImportPlan()
    if included {
      fleetBridge.multiServerImportProbeTask?.cancel()
      fleetBridge.multiServerImportProbeGeneration &+= 1
      let probeGen = fleetBridge.multiServerImportProbeGeneration
      fleetBridge.isMultiServerImportProbing = true
      fleetBridge.multiServerImportProbeTask = Task { @MainActor [weak self] in
        await self?.runMultiServerImportProbes(probeGen: probeGen, forceLiveRefresh: false)
      }
    }
  }

  /// Updates an explicit download directory override for one server in the review plan.
  func setMultiServerImportDownloadDir(_ rawPath: String, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    let normalized = Self.nonBlankTrimmed(rawPath)
    fleetBridge.multiServerImportDrafts[index].downloadDirOverride = normalized
    fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = []
    if let existing = fleetBridge.multiServerImportProbes[serverID] {
      fleetBridge.multiServerImportProbes[serverID] = MultiServerImportServerProbe(
        profile: existing.profile,
        connectionGeneration: existing.connectionGeneration,
        isAvailable: existing.isAvailable,
        unavailableReason: existing.unavailableReason,
        isHeld: existing.isHeld,
        sessionDownloadDir: existing.sessionDownloadDir,
        isPTSafe: existing.isPTSafe,
        unsafeProtocols: existing.unsafeProtocols,
        availableSpace: .unknown(reason: nil),
        existingTorrentNamesByHash: existing.existingTorrentNamesByHash,
        inventoryError: existing.inventoryError,
        identitySnapshot: existing.identitySnapshot,
        baselineIdentity: existing.baselineIdentity,
        supportedCategories: existing.supportedCategories,
        categoriesLoaded: existing.categoriesLoaded,
        supportsLabels: existing.supportsLabels
      )
    }
    rebuildMultiServerImportPlan()
    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    let probeGen = fleetBridge.multiServerImportProbeGeneration
    fleetBridge.isMultiServerImportProbing = true
    fleetBridge.multiServerImportProbeTask = Task { @MainActor [weak self] in
      await self?.runMultiServerImportProbes(probeGen: probeGen, forceLiveRefresh: false)
    }
  }

  /// Updates an explicit category override for one category-capable server in the review plan.
  func setMultiServerImportCategory(_ rawCategory: String, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    let normalized = TorrentCategoryUtility.normalizeName(rawCategory)
    fleetBridge.multiServerImportDrafts[index].categoryOverride = normalized
    rebuildMultiServerImportPlan()
  }

  /// Updates the proposed start/paused state for one server in the review plan.
  func setMultiServerImportPaused(_ paused: Bool, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    fleetBridge.multiServerImportDrafts[index].pausedOverride = paused
    rebuildMultiServerImportPlan()
  }

  /// Records explicit user acknowledgement for the current review-required warnings on one server.
  func setMultiServerImportReviewAcknowledged(_ acknowledged: Bool, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    if acknowledged,
      let currentTarget = fleetBridge.multiServerImportPlan?.targets.first(where: {
        $0.serverID == serverID
      })
    {
      fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = Set(
        currentTarget.warnings.filter { $0.severity == .requiresReview }
      )
    } else {
      fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = []
    }
    rebuildMultiServerImportPlan()
  }

  /// Executes all ready targets once without switching the active server profile.
  @discardableResult
  func executeMultiServerImportReview() async -> MultiServerImportExecutionResult? {
    guard let plan = fleetBridge.multiServerImportPlan,
      plan.canExecute,
      !fleetBridge.isMultiServerImportExecuting,
      !fleetBridge.isMultiServerImportProbing
    else {
      return nil
    }

    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    fleetBridge.isMultiServerImportExecuting = true

    let watchFolderSourceURL: URL?
    if let candidate = watchFolder.pendingMultiServerWatchFolderSourceURL,
      case .torrentFile(let metadata, _) = plan.source,
      metadata.sourceURL?.standardizedFileURL == candidate
    {
      watchFolderSourceURL = candidate
    } else {
      watchFolderSourceURL = nil
    }

    let config = currentMultiServerImportConfig()
    let dependencies = MultiServerImportDependencies(
      resolveServer: { [weak self] serverID in
        await MainActor.run { () -> MultiServerImportResolvedServer? in
          guard let self, let profile = self.profilesByID[serverID] else { return nil }
          self.syncFleetConnectionGenerations()
          let generation = self.fleetConnectionGeneration(for: serverID)
          let isHeld = self.isServerHeldForRouting(serverID)
          let isSelected = serverID == self.selectedProfileID
          let effectiveProfile = self.effectiveConnectionProfile(for: profile)
          let backend: (any TorrentBackend)? =
            isHeld
            ? nil
            : (isSelected && self.connectionState.isConnected
              ? self.client
              : self.makeBackend(for: effectiveProfile))
          return MultiServerImportResolvedServer(
            profile: profile,
            connectionProfile: effectiveProfile,
            connectionGeneration: generation,
            isAvailable: !isHeld && (isSelected ? self.connectionState.isConnected : true),
            isHeld: isHeld,
            unavailableReason: isHeld
              ? L10n.string("Server is held for restore review or credential recovery.")
              : (isSelected && !self.connectionState.isConnected
                ? L10n.string("Server is disconnected.") : nil),
            identitySnapshot: nil,
            backend: backend
          )
        }
      },
      logStore: batchOperationLogStore,
      nowProvider: nowProvider,
      isPTSafeModeEnabled: { [weak self] in
        await MainActor.run { () -> Bool in
          self?.ptSafeModeEnabled ?? true
        }
      }
    )

    let task = Task { @MainActor [weak self] () -> MultiServerImportExecutionResult in
      let result = await MultiServerImportCoordinator.execute(
        plan: plan,
        config: config,
        dependencies: dependencies
      )
      guard let self else { return result }
      self.reloadBatchOperationHistory()
      self.fleetBridge.multiServerImportResult = result
      self.fleetBridge.isMultiServerImportExecuting = false
      self.fleetBridge.multiServerImportExecutionTask = nil
      if let watchFolderSourceURL,
        self.watchFolder.pendingMultiServerWatchFolderSourceURL == watchFolderSourceURL,
        Self.shouldTrashWatchFolderSource(for: result, plan: plan)
      {
        self.watchFolder.pendingMultiServerWatchFolderSourceURL = nil
        self.watchFolder.lastMultiServerWatchFolderCleanupTask = self.finishWatchFolderSheetAdd(
          for: watchFolderSourceURL,
          fromWatchFolder: true
        )
      }
      self.emitMultiServerImportNotice(for: result)
      return result
    }

    fleetBridge.multiServerImportExecutionTask = task
    return await task.value
  }

  /// Opens Operation History directly from the multi-server import results view.
  func openOperationHistoryFromMultiServerImport() {
    guard !fleetBridge.isMultiServerImportExecuting else { return }
    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    pendingMainWindowSheet = .batchHistory
    fleetBridge.isMultiServerImportSheetPresented = false
    clearMultiServerImportState()
  }

  /// Dismisses the multi-server import review sheet without changing active server selection.
  func dismissMultiServerImportSheet() {
    guard !fleetBridge.isMultiServerImportExecuting else { return }
    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeGeneration &+= 1
    fleetBridge.isMultiServerImportSheetPresented = false
    clearMultiServerImportState()
  }

  // MARK: - Private Helpers

  private func clearMultiServerImportState() {
    fleetBridge.multiServerImportSource = nil
    watchFolder.pendingMultiServerWatchFolderSourceURL = nil
    fleetBridge.multiServerImportDrafts = []
    fleetBridge.multiServerImportProbes = [:]
    fleetBridge.multiServerImportPlan = nil
    fleetBridge.multiServerImportResult = nil
    fleetBridge.isMultiServerImportProbing = false
  }

  static func watchFolderSourceURL(
    for source: MultiServerImportSource,
    fromWatchFolder: Bool
  ) -> URL? {
    guard fromWatchFolder,
      case .torrentFile(let metadata, _) = source,
      let sourceURL = metadata.sourceURL,
      sourceURL.isFileURL
    else {
      return nil
    }
    return sourceURL.standardizedFileURL
  }

  static func shouldTrashWatchFolderSource(
    for result: MultiServerImportExecutionResult,
    plan: MultiServerImportReviewPlan
  ) -> Bool {
    let intendedTargets = plan.targets.filter { $0.disposition != .excludedByUser }
    guard !intendedTargets.isEmpty,
      result.targetOutcomes.count == intendedTargets.count,
      result.totalCounts.confirmed > 0
    else {
      return false
    }
    let intendedServerIDs = Set(intendedTargets.map(\.serverID))
    let outcomeServerIDs = Set(result.targetOutcomes.map(\.serverID))
    guard intendedServerIDs == outcomeServerIDs else {
      return false
    }
    return result.targetOutcomes.allSatisfy { outcome in
      switch outcome.status {
      case .confirmed:
        return true
      case .skipped:
        return outcome.failureCategory == .duplicate || outcome.failureCategory == .noChange
      case .requested, .failed, .unknown:
        return false
      }
    }
  }

  private func defaultMultiServerImportSelectionOrder() -> [UUID] {
    var result: [UUID] = [selectedProfileID]
    if let second = profiles.first(where: { $0.id != selectedProfileID }) {
      result.append(second.id)
    }
    return result
  }

  private func currentMultiServerImportConfig() -> MultiServerImportConfig {
    let base = fleetBridge.multiServerImportConfig
    guard base.ptSafeModeEnabled != ptSafeModeEnabled else {
      return base
    }
    let updated = MultiServerImportConfig(
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: base.enforcePTSafeModeIfUnsafe,
      trackerProfiles: base.trackerProfiles,
      trackerProfilesUnreadable: base.trackerProfilesUnreadable,
      hitAndRunPolicy: base.hitAndRunPolicy,
      defaultPaused: base.defaultPaused,
      defaultDownloadDir: base.defaultDownloadDir,
      defaultCategory: base.defaultCategory,
      defaultLabels: base.defaultLabels,
      requestTimeout: base.requestTimeout
    )
    fleetBridge.multiServerImportConfig = updated
    return updated
  }

  private func rebuildMultiServerImportPlan() {
    guard let source = fleetBridge.multiServerImportSource else {
      fleetBridge.multiServerImportPlan = nil
      return
    }
    let config = currentMultiServerImportConfig()
    var probes = fleetBridge.multiServerImportProbes
    for profile in profiles where probes[profile.id] == nil {
      probes[profile.id] = MultiServerImportServerProbe(
        profile: profile,
        connectionGeneration: fleetConnectionGeneration(for: profile.id),
        isAvailable: !isServerHeldForRouting(profile.id),
        isHeld: isServerHeldForRouting(profile.id),
        baselineIdentity: serverIdentitiesByProfileID[profile.id]
      )
    }
    fleetBridge.multiServerImportPlan = MultiServerImportCoordinator.buildReview(
      source: source,
      drafts: fleetBridge.multiServerImportDrafts,
      probesByServerID: probes,
      allServers: profiles,
      config: config,
      now: nowProvider()
    )
  }

  private func emitMultiServerImportNotice(for result: MultiServerImportExecutionResult) {
    let counts = result.totalCounts
    if result.isMixedResult {
      showNotice(
        L10n.format(
          "Multi-server import finished with mixed results: %lld confirmed, %lld skipped, "
            + "%lld failed, %lld unknown.",
          counts.confirmed,
          counts.skipped,
          counts.failed,
          counts.unknown
        ),
        style: .warning
      )
    } else if counts.failed > 0 || counts.unknown > 0 {
      showNotice(
        L10n.format(
          "Multi-server import finished: %lld failed, %lld unknown, %lld skipped.",
          counts.failed,
          counts.unknown,
          counts.skipped
        ),
        style: .error
      )
    } else if counts.confirmed > 0 {
      showNotice(
        L10n.format(
          "Multi-server import added %lld copy(ies) (%lld skipped).",
          counts.confirmed,
          counts.skipped
        ),
        style: .success
      )
    }
  }

  private static func nonBlankTrimmed(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func probeSingleServer(
    profile: ServerProfile,
    generation: UInt64,
    backend: any TorrentBackend,
    source: MultiServerImportSource,
    requestedDir: String?,
    baselineIdentity: ServerIdentitySnapshot?,
    cachedSelectedSession: SessionConfig?,
    cachedSelectedStats: SessionStats?,
    cachedSelectedTorrents: [Torrent]?
  ) async -> MultiServerImportServerProbe {
    let session: SessionConfig
    if let cachedSelectedSession {
      session = cachedSelectedSession
    } else {
      do {
        session = try await backend.getSession()
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return MultiServerImportServerProbe(
          profile: profile,
          connectionGeneration: generation,
          isAvailable: false,
          unavailableReason: SensitiveTextRedactor.redactSensitiveText(detail),
          baselineIdentity: baselineIdentity
        )
      }
    }

    let sessionDir = nonBlankTrimmed(session.downloadDir)
    let spaceQueryPath = requestedDir ?? sessionDir
    let availableSpace: MultiServerImportAvailableSpace
    if let spaceQueryPath,
      let safePath = ImportRoutingResolver.validatePathSafety(spaceQueryPath)
    {
      do {
        let freeSpace = try await backend.getFreeSpace(path: safePath)
        if freeSpace.sizeBytes >= 0 {
          availableSpace = .known(bytes: freeSpace.sizeBytes, path: safePath)
        } else {
          availableSpace = .unknown(reason: nil)
        }
      } catch {
        availableSpace = .unknown(reason: nil)
      }
    } else {
      availableSpace = .unknown(reason: nil)
    }

    var existingByHash: [String: String] = [:]
    var inventoryError: String?
    var identitySnapshot: ServerIdentitySnapshot?
    let hashesToCheck = Set(source.canonicalInfoHashes)
    if let cachedSelectedTorrents, let cachedSelectedStats {
      for torrent in cachedSelectedTorrents {
        if torrent.id.isCanonicalInfoHash {
          let key = torrent.id.rawValue.lowercased()
          if hashesToCheck.contains(key) {
            existingByHash[key] = torrent.name
          }
        }
      }
      identitySnapshot = ServerIdentitySnapshot.capture(
        engine: profile.engine,
        session: session,
        stats: cachedSelectedStats,
        torrents: cachedSelectedTorrents
      )
    } else {
      do {
        let summaries = try await backend.getFleetTorrentSummaries(
          timeout: FleetMonitor.defaultRequestTimeout
        )
        for summary in summaries {
          if summary.id.isCanonicalInfoHash {
            let key = summary.id.rawValue.lowercased()
            if hashesToCheck.contains(key) {
              existingByHash[key] = summary.name
            }
          }
        }
        let stats = SessionStats(
          activeTorrentCount: summaries.filter(\.isActive).count,
          downloadSpeed: summaries.reduce(0) { $0 + $1.rateDownload },
          pausedTorrentCount: summaries.filter { $0.status == .stopped }.count,
          torrentCount: summaries.count,
          uploadSpeed: summaries.reduce(0) { $0 + $1.rateUpload }
        )
        identitySnapshot = ServerIdentitySnapshot.capture(
          engine: profile.engine,
          session: session,
          stats: stats,
          summaries: summaries
        )
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        inventoryError = SensitiveTextRedactor.redactSensitiveText(detail)
      }
    }

    let categories: [TorrentCategory]
    let categoriesLoaded: Bool
    if profile.capabilities.supportsCategories {
      do {
        categories = try await backend.getCategories()
        categoriesLoaded = true
      } catch {
        categories = []
        categoriesLoaded = false
      }
    } else {
      categories = []
      categoriesLoaded = false
    }

    return MultiServerImportServerProbe(
      profile: profile,
      connectionGeneration: generation,
      isAvailable: true,
      sessionDownloadDir: sessionDir,
      isPTSafe: session.isPTSafe,
      unsafeProtocols: session.unsafeProtocols,
      availableSpace: availableSpace,
      existingTorrentNamesByHash: existingByHash,
      inventoryError: inventoryError,
      identitySnapshot: identitySnapshot,
      baselineIdentity: baselineIdentity,
      supportedCategories: categories,
      categoriesLoaded: categoriesLoaded,
      supportsLabels: session.supportsLabels
    )
  }
}
