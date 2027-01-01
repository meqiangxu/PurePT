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
    initialPausedOverride: Bool? = nil,
    initialDownloadDir: String? = nil,
    initialCategory: String? = nil,
    initialLabels: [String] = [],
    transitionFromAddSheet: Bool = false,
    fromWatchFolder: Bool = false,
    watchFolderSourceSignature: WatchFolderMonitor.FileSignature? = nil
  ) {
    guard !fleetBridge.isMultiServerImportExecuting else {
      showNotice(L10n.string("A multi-server import is already running."), style: .warning)
      return
    }
    cancelAllMultiServerImportProbes()
    let orderedIDs = initialServerIDs ?? defaultMultiServerImportSelectionOrder()
    var seen = Set<UUID>()
    let uniqueSelectedIDs = orderedIDs.filter { id in
      seen.insert(id).inserted && profilesByID[id] != nil
    }
    let includedSet = Set(uniqueSelectedIDs)
    var drafts: [MultiServerImportTargetDraft] = []
    drafts.reserveCapacity(profiles.count)
    for (index, id) in uniqueSelectedIDs.enumerated() {
      drafts.append(
        MultiServerImportTargetDraft(
          serverID: id,
          isIncluded: true,
          pausedOverride: index == 0 ? initialPausedOverride : nil
        )
      )
    }
    for profile in profiles where !includedSet.contains(profile.id) {
      drafts.append(MultiServerImportTargetDraft(serverID: profile.id, isIncluded: false))
    }

    fleetBridge.multiServerImportSource = source
    let watchFolderSource = Self.watchFolderSource(
      for: source,
      fromWatchFolder: fromWatchFolder,
      signature: watchFolderSourceSignature
    )
    watchFolder.pendingMultiServerWatchFolderSourceURL = watchFolderSource?.url
    watchFolder.pendingMultiServerWatchFolderSourceSignature = watchFolderSource?.signature
    watchFolder.lastMultiServerWatchFolderCleanupTask = nil
    fleetBridge.multiServerImportDrafts = drafts
    fleetBridge.multiServerImportPathInputDrafts = [:]
    fleetBridge.multiServerImportProbes = [:]
    fleetBridge.multiServerImportProbeMonitorGenerations = [:]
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

    let initialProbeGen = fleetBridge.multiServerImportProbeGeneration
    fleetBridge.multiServerImportIsFullProbing = true
    updateMultiServerImportProbingState()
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

    commitAllMultiServerImportDownloadDirDrafts(scheduleProbes: false)
    cancelAllMultiServerImportProbes()
    let probeGen = fleetBridge.multiServerImportProbeGeneration
    fleetBridge.multiServerImportIsFullProbing = true
    updateMultiServerImportProbingState()

    let task = Task<Void, Never> { @MainActor [weak self] in
      await self?.runMultiServerImportProbes(probeGen: probeGen, forceLiveRefresh: true)
    }
    fleetBridge.multiServerImportProbeTask = task
    await task.value
  }

  private func runMultiServerImportProbes(probeGen: UInt64, forceLiveRefresh: Bool) async {
    defer {
      if fleetBridge.multiServerImportProbeGeneration == probeGen {
        fleetBridge.multiServerImportIsFullProbing = false
        fleetBridge.multiServerImportProbeTask = nil
        updateMultiServerImportProbingState()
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

    var probeEntries:
      [UUID: (
        probe: MultiServerImportServerProbe,
        monitorGeneration: UInt64,
        targetDestGen: UInt64
      )] = [:]
    for profile in profilesSnapshot {
      let generation = fleetConnectionGeneration(for: profile.id)
      let targetDestGen = fleetBridge.multiServerImportDestinationProbeGenerations[profile.id] ?? 0
      let isHeld = heldIDs.contains(profile.id)
      let resolvedBinding = resolveBoundRoutedEndpoint(for: profile)
      let displayProfile =
        resolvedBinding.map {
          Self.profileWithResolvedActiveEndpoint(profile, activeEndpoint: $0.activeEndpoint)
        } ?? profile
      let probeGeneration = resolvedBinding?.generation ?? generation
      let monitorGeneration = resolvedBinding?.monitorGeneration ?? 0
      if !includedIDs.contains(profile.id) {
        probeEntries[profile.id] = (
          probe: MultiServerImportServerProbe(
            profile: displayProfile,
            connectionGeneration: probeGeneration,
            isAvailable: resolvedBinding != nil,
            unavailableReason: resolvedBinding == nil
              ? Self.unauthorizedEndpointReason() : nil,
            isHeld: isHeld,
            baselineIdentity: baselines[profile.id]
          ),
          monitorGeneration: monitorGeneration,
          targetDestGen: targetDestGen
        )
        continue
      }

      guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
        return
      }

      let draft = fleetBridge.multiServerImportDrafts.first { $0.serverID == profile.id }
      let requestedDir = Self.resolvedDownloadDir(
        for: profile,
        source: source,
        draft: draft,
        config: configSnapshot,
        profiles: profilesSnapshot,
        heldIDs: heldIDs
      )
      if isHeld {
        probeEntries[profile.id] = (
          probe: MultiServerImportServerProbe(
            profile: displayProfile,
            connectionGeneration: probeGeneration,
            isAvailable: false,
            unavailableReason: L10n.string("Server is held for restore review or credentials."),
            isHeld: true,
            baselineIdentity: baselines[profile.id]
          ),
          monitorGeneration: monitorGeneration,
          targetDestGen: targetDestGen
        )
        continue
      }

      let isSelected = profile.id == selectedID
      guard let initialBinding = resolvedBinding else {
        probeEntries[profile.id] = (
          probe: MultiServerImportServerProbe(
            profile: profile,
            connectionGeneration: generation,
            isAvailable: false,
            unavailableReason: Self.unauthorizedEndpointReason(),
            isHeld: false,
            baselineIdentity: baselines[profile.id]
          ),
          monitorGeneration: 0,
          targetDestGen: targetDestGen
        )
        continue
      }

      guard
        let verified = await resolveAndVerifyMultiServerBinding(
          serverID: profile.id,
          expectedProfile: profile,
          expectedBinding: initialBinding,
          expectedIsSelected: isSelected
        )
      else {
        guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
          return
        }
        probeEntries[profile.id] = (
          probe: MultiServerImportServerProbe(
            profile: displayProfile,
            connectionGeneration: initialBinding.generation,
            isAvailable: false,
            unavailableReason: Self.connectionChangedReason(),
            isHeld: isServerHeldForRouting(profile.id),
            baselineIdentity: baselines[profile.id]
          ),
          monitorGeneration: initialBinding.monitorGeneration ?? 0,
          targetDestGen: targetDestGen
        )
        continue
      }
      guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
        return
      }

      let backend: any TorrentBackend =
        isSelected ? selectedClient : makeBackend(for: verified.binding.effectiveProfile)
      let probe = await Self.probeSingleServer(
        profile: verified.displayProfile,
        generation: verified.binding.generation,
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
      if await resolveAndVerifyMultiServerBinding(
        serverID: profile.id,
        expectedProfile: verified.rawProfile,
        expectedBinding: verified.binding,
        expectedIsSelected: isSelected
      ) == nil {
        guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
          return
        }
        probeEntries[profile.id] = (
          probe: MultiServerImportServerProbe(
            profile: verified.displayProfile,
            connectionGeneration: verified.binding.generation,
            isAvailable: false,
            unavailableReason: Self.connectionChangedReason(),
            isHeld: isServerHeldForRouting(profile.id),
            baselineIdentity: baselines[profile.id]
          ),
          monitorGeneration: verified.binding.monitorGeneration ?? 0,
          targetDestGen: targetDestGen
        )
        continue
      }
      guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
        return
      }
      probeEntries[profile.id] = (
        probe: probe,
        monitorGeneration: verified.binding.monitorGeneration ?? 0,
        targetDestGen: targetDestGen
      )
    }

    guard !Task.isCancelled, fleetBridge.multiServerImportProbeGeneration == probeGen else {
      return
    }
    var mergedProbes: [UUID: MultiServerImportServerProbe] = [:]
    var mergedMonitorGenerations: [UUID: UInt64] = [:]
    var staleDestinationServerIDs: [UUID] = []
    for (serverID, entry) in probeEntries {
      mergedMonitorGenerations[serverID] = entry.monitorGeneration
      let latestDestGen = fleetBridge.multiServerImportDestinationProbeGenerations[serverID] ?? 0
      if latestDestGen != entry.targetDestGen {
        let preservedSpace: MultiServerImportAvailableSpace
        let previousMonitorGen = fleetBridge.multiServerImportProbeMonitorGenerations[serverID]
        if entry.probe.isAvailable,
          !entry.probe.isHeld,
          let previousProbe = fleetBridge.multiServerImportProbes[serverID],
          previousProbe.connectionGeneration == entry.probe.connectionGeneration,
          previousProbe.profile.activeEndpoint == entry.probe.profile.activeEndpoint,
          previousMonitorGen == entry.monitorGeneration
        {
          preservedSpace = previousProbe.availableSpace
        } else {
          preservedSpace = .unknown(reason: nil)
        }
        mergedProbes[serverID] = Self.replacingAvailableSpace(
          on: entry.probe,
          with: preservedSpace
        )
        let isStillIncluded =
          fleetBridge.multiServerImportDrafts.first(where: { $0.serverID == serverID })?.isIncluded
          == true
        if fleetBridge.multiServerImportDestinationProbeTasks[serverID] == nil,
          entry.probe.isAvailable,
          !entry.probe.isHeld,
          isStillIncluded
        {
          staleDestinationServerIDs.append(serverID)
        }
      } else {
        mergedProbes[serverID] = entry.probe
      }
    }
    fleetBridge.multiServerImportProbes = mergedProbes
    fleetBridge.multiServerImportProbeMonitorGenerations = mergedMonitorGenerations
    rebuildMultiServerImportPlan()
    for serverID in staleDestinationServerIDs {
      scheduleMultiServerImportDestinationProbe(for: serverID, immediate: true)
    }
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
    if !included {
      commitMultiServerImportDownloadDir(for: serverID, schedulePendingProbe: false)
      cancelMultiServerImportDestinationProbe(for: serverID)
    }
    rebuildMultiServerImportPlan()
    if included {
      cancelAllMultiServerImportProbes()
      let probeGen = fleetBridge.multiServerImportProbeGeneration
      fleetBridge.multiServerImportIsFullProbing = true
      updateMultiServerImportProbingState()
      fleetBridge.multiServerImportProbeTask = Task { @MainActor [weak self] in
        await self?.runMultiServerImportProbes(probeGen: probeGen, forceLiveRefresh: false)
      }
    }
  }

  /// Returns the raw editing text for a server's Target Path field, preserving drafts mid-edit.
  func multiServerImportDownloadDirDraft(for serverID: UUID) -> String {
    if let rawDraft = fleetBridge.multiServerImportPathInputDrafts[serverID] {
      return rawDraft
    }
    if let override = fleetBridge.multiServerImportDrafts
      .first(where: { $0.serverID == serverID })?.downloadDirOverride
    {
      return override
    }
    return fleetBridge.multiServerImportPlan?.targets
      .first(where: { $0.serverID == serverID })?.targetPath ?? ""
  }

  /// Updates the raw Target Path draft and debounces destination checks for only the edited server.
  func setMultiServerImportDownloadDir(_ rawPath: String, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    fleetBridge.multiServerImportPathInputDrafts[serverID] = rawPath
    let previousNormalized = fleetBridge.multiServerImportDrafts[index].downloadDirOverride
    let normalized = Self.nonBlankTrimmed(rawPath)
    guard previousNormalized != normalized else {
      return
    }
    fleetBridge.multiServerImportDrafts[index].downloadDirOverride = normalized
    fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = []
    if let existing = fleetBridge.multiServerImportProbes[serverID] {
      fleetBridge.multiServerImportProbes[serverID] = Self.replacingAvailableSpace(
        on: existing,
        with: .unknown(reason: nil)
      )
    }
    rebuildMultiServerImportPlan()
    scheduleMultiServerImportDestinationProbe(for: serverID, immediate: false)
  }

  /// Normalizes and commits a server's raw Target Path editing draft.
  func commitMultiServerImportDownloadDir(
    for serverID: UUID,
    schedulePendingProbe: Bool = true
  ) {
    guard !fleetBridge.isMultiServerImportExecuting else { return }
    guard let rawDraft = fleetBridge.multiServerImportPathInputDrafts.removeValue(forKey: serverID),
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      if schedulePendingProbe,
        fleetBridge.multiServerImportDestinationProbeTasks[serverID] != nil,
        fleetBridge.multiServerImportActiveDestinationProbeGenerations[serverID] == nil
      {
        scheduleMultiServerImportDestinationProbe(for: serverID, immediate: true)
      }
      return
    }
    let normalized = Self.nonBlankTrimmed(rawDraft)
    if fleetBridge.multiServerImportDrafts[index].downloadDirOverride != normalized {
      fleetBridge.multiServerImportDrafts[index].downloadDirOverride = normalized
      fleetBridge.multiServerImportDrafts[index].acknowledgedWarnings = []
      if let existing = fleetBridge.multiServerImportProbes[serverID] {
        fleetBridge.multiServerImportProbes[serverID] = Self.replacingAvailableSpace(
          on: existing,
          with: .unknown(reason: nil)
        )
      }
      rebuildMultiServerImportPlan()
      if schedulePendingProbe {
        scheduleMultiServerImportDestinationProbe(for: serverID, immediate: true)
      }
    } else if schedulePendingProbe,
      fleetBridge.multiServerImportDestinationProbeTasks[serverID] != nil,
      fleetBridge.multiServerImportActiveDestinationProbeGenerations[serverID] == nil
    {
      scheduleMultiServerImportDestinationProbe(for: serverID, immediate: true)
    }
  }

  private func commitAllMultiServerImportDownloadDirDrafts(scheduleProbes: Bool) {
    let pendingServerIDs = Array(fleetBridge.multiServerImportPathInputDrafts.keys)
    for serverID in pendingServerIDs {
      commitMultiServerImportDownloadDir(for: serverID, schedulePendingProbe: scheduleProbes)
    }
  }

  private func updateMultiServerImportProbingState() {
    fleetBridge.isMultiServerImportProbing =
      fleetBridge.multiServerImportIsFullProbing
      || !fleetBridge.multiServerImportActiveDestinationProbeGenerations.isEmpty
  }

  private func cancelMultiServerImportDestinationProbe(for serverID: UUID) {
    fleetBridge.multiServerImportDestinationProbeTasks.removeValue(forKey: serverID)?.cancel()
    fleetBridge.multiServerImportDestinationProbeGenerations[serverID, default: 0] &+= 1
    if fleetBridge.multiServerImportActiveDestinationProbeGenerations.removeValue(
      forKey: serverID
    ) != nil {
      updateMultiServerImportProbingState()
    }
  }

  func cancelAllMultiServerImportProbes() {
    fleetBridge.multiServerImportProbeTask?.cancel()
    fleetBridge.multiServerImportProbeTask = nil
    fleetBridge.multiServerImportProbeGeneration &+= 1
    fleetBridge.multiServerImportIsFullProbing = false
    for (serverID, task) in fleetBridge.multiServerImportDestinationProbeTasks {
      task.cancel()
      fleetBridge.multiServerImportDestinationProbeGenerations[serverID, default: 0] &+= 1
    }
    fleetBridge.multiServerImportDestinationProbeTasks.removeAll()
    fleetBridge.multiServerImportActiveDestinationProbeGenerations.removeAll()
    updateMultiServerImportProbingState()
  }

  private func scheduleMultiServerImportDestinationProbe(for serverID: UUID, immediate: Bool) {
    cancelMultiServerImportDestinationProbe(for: serverID)
    let probeGen = fleetBridge.multiServerImportDestinationProbeGenerations[serverID] ?? 1
    let debounceNanos = immediate ? 0 : fleetBridge.multiServerImportPathDebounceNanoseconds
    fleetBridge.multiServerImportDestinationProbeTasks[serverID] = Task { @MainActor [weak self] in
      await self?.runMultiServerImportDestinationProbe(
        for: serverID,
        probeGen: probeGen,
        debounceNanoseconds: debounceNanos
      )
    }
  }

  private func runMultiServerImportDestinationProbe(
    for serverID: UUID,
    probeGen: UInt64,
    debounceNanoseconds: UInt64
  ) async {
    defer {
      if fleetBridge.multiServerImportActiveDestinationProbeGenerations[serverID] == probeGen {
        fleetBridge.multiServerImportActiveDestinationProbeGenerations.removeValue(forKey: serverID)
        updateMultiServerImportProbingState()
      }
      if fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen {
        fleetBridge.multiServerImportDestinationProbeTasks[serverID] = nil
      }
    }

    if debounceNanoseconds > 0 {
      do {
        try await Task.sleep(nanoseconds: debounceNanoseconds)
      } catch {
        return
      }
    }

    guard !Task.isCancelled,
      fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
      let source = fleetBridge.multiServerImportSource,
      !fleetBridge.isMultiServerImportExecuting,
      let profile = profilesByID[serverID],
      let draft = fleetBridge.multiServerImportDrafts.first(where: { $0.serverID == serverID }),
      draft.isIncluded
    else {
      return
    }

    let existingProbe = fleetBridge.multiServerImportProbes[serverID]
    let heldIDs = Set(profiles.filter { isServerHeldForRouting($0.id) }.map(\.id))
    guard !heldIDs.contains(serverID) else { return }

    let configSnapshot = currentMultiServerImportConfig()
    let profilesSnapshot = profiles
    let requestedDir = Self.resolvedDownloadDir(
      for: profile,
      source: source,
      draft: draft,
      config: configSnapshot,
      profiles: profilesSnapshot,
      heldIDs: heldIDs
    )

    syncFleetConnectionGenerations()
    let isSelected = serverID == selectedProfileID
    guard let initialBinding = resolveBoundRoutedEndpoint(for: profile) else {
      markMultiServerImportProbeUnavailable(
        for: serverID,
        profile: existingProbe?.profile ?? profile,
        generation: existingProbe?.connectionGeneration ?? fleetConnectionGeneration(for: serverID),
        reason: Self.unauthorizedEndpointReason()
      )
      return
    }
    let displayProfile = Self.profileWithResolvedActiveEndpoint(
      profile,
      activeEndpoint: initialBinding.activeEndpoint
    )

    if let existingProbe {
      guard existingProbe.isAvailable, !existingProbe.isHeld else {
        return
      }
      let expectedMonitorGen = fleetBridge.multiServerImportProbeMonitorGenerations[serverID]
      let monitorGenDrifted =
        expectedMonitorGen.map { (initialBinding.monitorGeneration ?? 0) != $0 } ?? false
      if existingProbe.connectionGeneration != initialBinding.generation
        || existingProbe.profile.activeEndpoint != initialBinding.activeEndpoint
        || monitorGenDrifted
      {
        markMultiServerImportProbeUnavailable(
          for: serverID,
          profile: existingProbe.profile,
          generation: existingProbe.connectionGeneration,
          reason: Self.connectionChangedReason()
        )
        return
      }
      guard existingProbe.isPTSafe != nil else {
        // Initial full probe has not completed for this server yet.
        return
      }
      let spaceQueryPath = requestedDir ?? existingProbe.sessionDownloadDir
      let availableSpace: MultiServerImportAvailableSpace
      if let spaceQueryPath,
        let safePath = ImportRoutingResolver.validatePathSafety(spaceQueryPath)
      {
        fleetBridge.multiServerImportActiveDestinationProbeGenerations[serverID] = probeGen
        updateMultiServerImportProbingState()
        guard
          let verified = await resolveAndVerifyMultiServerBinding(
            serverID: serverID,
            expectedProfile: profile,
            expectedBinding: initialBinding,
            expectedIsSelected: isSelected
          )
        else {
          guard !Task.isCancelled,
            fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
            fleetBridge.multiServerImportSource != nil,
            !fleetBridge.isMultiServerImportExecuting
          else {
            return
          }
          markMultiServerImportProbeUnavailable(
            for: serverID,
            profile: existingProbe.profile,
            generation: existingProbe.connectionGeneration,
            reason: Self.connectionChangedReason()
          )
          return
        }
        guard !Task.isCancelled,
          fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
          fleetBridge.multiServerImportSource != nil,
          !fleetBridge.isMultiServerImportExecuting
        else {
          return
        }
        let backend: any TorrentBackend =
          isSelected ? client : makeBackend(for: verified.binding.effectiveProfile)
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
        guard !Task.isCancelled,
          fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
          fleetBridge.multiServerImportSource != nil,
          !fleetBridge.isMultiServerImportExecuting
        else {
          return
        }
        guard
          await resolveAndVerifyMultiServerBinding(
            serverID: serverID,
            expectedProfile: verified.rawProfile,
            expectedBinding: verified.binding,
            expectedIsSelected: isSelected
          ) != nil
        else {
          guard !Task.isCancelled,
            fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
            fleetBridge.multiServerImportSource != nil,
            !fleetBridge.isMultiServerImportExecuting
          else {
            return
          }
          markMultiServerImportProbeUnavailable(
            for: serverID,
            profile: existingProbe.profile,
            generation: existingProbe.connectionGeneration,
            reason: Self.connectionChangedReason()
          )
          return
        }
      } else {
        availableSpace = .unknown(reason: nil)
      }

      guard !Task.isCancelled,
        fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
        fleetBridge.multiServerImportSource != nil,
        !fleetBridge.isMultiServerImportExecuting,
        let latestProbe = fleetBridge.multiServerImportProbes[serverID],
        latestProbe.isAvailable,
        !latestProbe.isHeld,
        latestProbe.connectionGeneration == initialBinding.generation,
        latestProbe.profile.activeEndpoint == initialBinding.activeEndpoint
      else {
        return
      }
      fleetBridge.multiServerImportProbes[serverID] = Self.replacingAvailableSpace(
        on: latestProbe,
        with: availableSpace
      )
      rebuildMultiServerImportPlan()
      return
    }

    guard fleetBridge.multiServerImportProbeTask == nil else {
      return
    }
    fleetBridge.multiServerImportActiveDestinationProbeGenerations[serverID] = probeGen
    updateMultiServerImportProbingState()
    guard
      let verified = await resolveAndVerifyMultiServerBinding(
        serverID: serverID,
        expectedProfile: profile,
        expectedBinding: initialBinding,
        expectedIsSelected: isSelected
      )
    else {
      guard !Task.isCancelled,
        fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
        fleetBridge.multiServerImportSource != nil,
        !fleetBridge.isMultiServerImportExecuting
      else {
        return
      }
      markMultiServerImportProbeUnavailable(
        for: serverID,
        profile: displayProfile,
        generation: initialBinding.generation,
        reason: Self.connectionChangedReason()
      )
      return
    }
    guard !Task.isCancelled,
      fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
      fleetBridge.multiServerImportSource != nil,
      !fleetBridge.isMultiServerImportExecuting
    else {
      return
    }
    let backend: any TorrentBackend =
      isSelected ? client : makeBackend(for: verified.binding.effectiveProfile)
    let probe = await Self.probeSingleServer(
      profile: verified.displayProfile,
      generation: verified.binding.generation,
      backend: backend,
      source: source,
      requestedDir: requestedDir,
      baselineIdentity: serverIdentitiesByProfileID[serverID],
      cachedSelectedSession: (isSelected && connectionState.isConnected) ? sessionConfig : nil,
      cachedSelectedStats: (isSelected && connectionState.isConnected) ? sessionStats : nil,
      cachedSelectedTorrents: (isSelected && connectionState.isConnected) ? torrents : nil
    )
    guard !Task.isCancelled,
      fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
      fleetBridge.multiServerImportSource != nil,
      !fleetBridge.isMultiServerImportExecuting
    else {
      return
    }
    guard
      await resolveAndVerifyMultiServerBinding(
        serverID: serverID,
        expectedProfile: verified.rawProfile,
        expectedBinding: verified.binding,
        expectedIsSelected: isSelected
      ) != nil
    else {
      guard !Task.isCancelled,
        fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
        fleetBridge.multiServerImportSource != nil,
        !fleetBridge.isMultiServerImportExecuting
      else {
        return
      }
      markMultiServerImportProbeUnavailable(
        for: serverID,
        profile: verified.displayProfile,
        generation: verified.binding.generation,
        reason: Self.connectionChangedReason()
      )
      return
    }
    guard !Task.isCancelled,
      fleetBridge.multiServerImportDestinationProbeGenerations[serverID] == probeGen,
      fleetBridge.multiServerImportSource != nil,
      !fleetBridge.isMultiServerImportExecuting
    else {
      return
    }
    fleetBridge.multiServerImportProbes[serverID] = probe
    fleetBridge.multiServerImportProbeMonitorGenerations[serverID] =
      verified.binding.monitorGeneration ?? 0
    rebuildMultiServerImportPlan()
  }

  /// Updates or explicitly clears the category override for one server in the review plan.
  func setMultiServerImportCategory(_ rawCategory: String, for serverID: UUID) {
    guard !fleetBridge.isMultiServerImportExecuting,
      let index = fleetBridge.multiServerImportDrafts.firstIndex(where: { $0.serverID == serverID })
    else {
      return
    }
    let trimmed = rawCategory.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      fleetBridge.multiServerImportDrafts[index].categoryOverride = .clear
    } else if let normalized = TorrentCategoryUtility.normalizeName(trimmed) {
      fleetBridge.multiServerImportDrafts[index].categoryOverride = .set(normalized)
    } else {
      return
    }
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
    guard !fleetBridge.isMultiServerImportExecuting,
      !fleetBridge.isMultiServerImportProbing
    else {
      return nil
    }
    commitAllMultiServerImportDownloadDirDrafts(scheduleProbes: false)
    guard let plan = fleetBridge.multiServerImportPlan,
      plan.canExecute
    else {
      return nil
    }

    cancelAllMultiServerImportProbes()
    fleetBridge.isMultiServerImportExecuting = true

    let watchFolderSource: (url: URL, signature: WatchFolderMonitor.FileSignature)?
    if let candidateURL = watchFolder.pendingMultiServerWatchFolderSourceURL,
      let candidateSignature = watchFolder.pendingMultiServerWatchFolderSourceSignature,
      case .torrentFile(let metadata, _) = plan.source,
      metadata.sourceURL?.standardizedFileURL == candidateURL
    {
      watchFolderSource = (url: candidateURL, signature: candidateSignature)
    } else {
      watchFolderSource = nil
    }

    let config = currentMultiServerImportConfig()
    let expectedMonitorGenerations = fleetBridge.multiServerImportProbeMonitorGenerations
    let dependencies = MultiServerImportDependencies(
      resolveServer: { [weak self] serverID in
        let initial = await MainActor.run {
          () -> (
            rawProfile: ServerProfile,
            displayProfile: ServerProfile,
            binding: BoundRoutedEndpoint,
            isSelected: Bool,
            immediateResult: MultiServerImportResolvedServer?
          )? in
          guard let self, let profile = self.profilesByID[serverID] else { return nil }
          self.syncFleetConnectionGenerations()
          let generation = self.fleetConnectionGeneration(for: serverID)
          let isHeld = self.isServerHeldForRouting(serverID)
          let isSelected = serverID == self.selectedProfileID
          guard let binding = self.resolveBoundRoutedEndpoint(for: profile) else {
            return (
              rawProfile: profile,
              displayProfile: profile,
              binding: BoundRoutedEndpoint(
                effectiveProfile: profile,
                activeEndpoint: profile.primaryEndpoint,
                connectionToken: profile.fleetConnectionToken,
                generation: generation,
                monitorGeneration: nil,
                sendStoredCredentials: false
              ),
              isSelected: isSelected,
              immediateResult: Self.unavailableResolvedServer(
                profile: profile,
                connectionProfile: profile,
                generation: generation,
                isHeld: isHeld,
                reason: Self.unauthorizedEndpointReason()
              )
            )
          }
          let displayProfile = Self.profileWithResolvedActiveEndpoint(
            profile,
            activeEndpoint: binding.activeEndpoint
          )
          if isHeld {
            return (
              rawProfile: profile,
              displayProfile: displayProfile,
              binding: binding,
              isSelected: isSelected,
              immediateResult: Self.unavailableResolvedServer(
                profile: displayProfile,
                connectionProfile: binding.effectiveProfile,
                generation: binding.generation,
                isHeld: true,
                reason: L10n.string("Server is held for restore review or credential recovery.")
              )
            )
          }
          if isSelected {
            let connected = self.connectionState.isConnected
            return (
              rawProfile: profile,
              displayProfile: displayProfile,
              binding: binding,
              isSelected: true,
              immediateResult: MultiServerImportResolvedServer(
                profile: displayProfile,
                connectionProfile: binding.effectiveProfile,
                connectionGeneration: binding.generation,
                isAvailable: connected,
                isHeld: false,
                unavailableReason: connected ? nil : L10n.string("Server is disconnected."),
                identitySnapshot: nil,
                backend: connected ? self.client : nil
              )
            )
          }
          if let expectedMonitorGen = expectedMonitorGenerations[serverID],
            (binding.monitorGeneration ?? 0) != expectedMonitorGen
          {
            return (
              rawProfile: profile,
              displayProfile: displayProfile,
              binding: binding,
              isSelected: false,
              immediateResult: Self.unavailableResolvedServer(
                profile: displayProfile,
                connectionProfile: binding.effectiveProfile,
                generation: binding.generation,
                isHeld: false,
                reason: Self.connectionChangedReason()
              )
            )
          }
          return (
            rawProfile: profile,
            displayProfile: displayProfile,
            binding: binding,
            isSelected: false,
            immediateResult: nil
          )
        }
        guard let initial else { return nil }
        if let immediateResult = initial.immediateResult {
          return immediateResult
        }
        guard let self else { return nil }
        guard
          let verified = await self.resolveAndVerifyMultiServerBinding(
            serverID: serverID,
            expectedProfile: initial.rawProfile,
            expectedBinding: initial.binding,
            expectedIsSelected: initial.isSelected
          )
        else {
          return await MainActor.run {
            Self.unavailableResolvedServer(
              profile: initial.displayProfile,
              connectionProfile: initial.binding.effectiveProfile,
              generation: initial.binding.generation,
              isHeld: false,
              reason: Self.connectionChangedReason()
            )
          }
        }
        let backend = await MainActor.run { () -> (any TorrentBackend)? in
          guard let currentProfile = self.profilesByID[serverID],
            !self.isServerHeldForRouting(serverID),
            (serverID == self.selectedProfileID) == initial.isSelected,
            currentProfile.matchesEndpointConfiguration(of: verified.rawProfile),
            let currentBinding = self.resolveBoundRoutedEndpoint(for: currentProfile),
            verified.binding.matches(currentBinding)
          else {
            return nil
          }
          return self.makeBackend(for: currentBinding.effectiveProfile)
        }
        guard let backend else {
          return await MainActor.run {
            Self.unavailableResolvedServer(
              profile: verified.displayProfile,
              connectionProfile: verified.binding.effectiveProfile,
              generation: verified.binding.generation,
              isHeld: false,
              reason: Self.connectionChangedReason()
            )
          }
        }
        return MultiServerImportResolvedServer(
          profile: verified.displayProfile,
          connectionProfile: verified.binding.effectiveProfile,
          connectionGeneration: verified.binding.generation,
          isAvailable: true,
          isHeld: false,
          unavailableReason: nil,
          identitySnapshot: nil,
          backend: backend
        )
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
      if let watchFolderSource,
        self.watchFolder.pendingMultiServerWatchFolderSourceURL == watchFolderSource.url,
        self.watchFolder.pendingMultiServerWatchFolderSourceSignature
          == watchFolderSource.signature,
        Self.shouldTrashWatchFolderSource(for: result, plan: plan)
      {
        self.watchFolder.pendingMultiServerWatchFolderSourceURL = nil
        self.watchFolder.pendingMultiServerWatchFolderSourceSignature = nil
        self.watchFolder.lastMultiServerWatchFolderCleanupTask = self.finishWatchFolderSheetAdd(
          for: watchFolderSource.url,
          fromWatchFolder: true,
          expectedSignature: watchFolderSource.signature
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
    cancelAllMultiServerImportProbes()
    pendingMainWindowSheet = .batchHistory
    fleetBridge.isMultiServerImportSheetPresented = false
    clearMultiServerImportState()
  }

  /// Dismisses the multi-server import review sheet without changing active server selection.
  func dismissMultiServerImportSheet() {
    guard !fleetBridge.isMultiServerImportExecuting else { return }
    cancelAllMultiServerImportProbes()
    fleetBridge.isMultiServerImportSheetPresented = false
    clearMultiServerImportState()
  }

  // MARK: - Private Helpers

  func clearMultiServerImportState() {
    fleetBridge.multiServerImportSource = nil
    watchFolder.pendingMultiServerWatchFolderSourceURL = nil
    watchFolder.pendingMultiServerWatchFolderSourceSignature = nil
    fleetBridge.multiServerImportDrafts = []
    fleetBridge.multiServerImportPathInputDrafts = [:]
    fleetBridge.multiServerImportProbes = [:]
    fleetBridge.multiServerImportProbeMonitorGenerations = [:]
    fleetBridge.multiServerImportPlan = nil
    fleetBridge.multiServerImportResult = nil
    fleetBridge.multiServerImportIsFullProbing = false
    fleetBridge.multiServerImportActiveDestinationProbeGenerations = [:]
    updateMultiServerImportProbingState()
  }

  static func watchFolderSource(
    for source: MultiServerImportSource,
    fromWatchFolder: Bool,
    signature: WatchFolderMonitor.FileSignature?
  ) -> (url: URL, signature: WatchFolderMonitor.FileSignature)? {
    guard let signature,
      let url = watchFolderSourceURL(for: source, fromWatchFolder: fromWatchFolder)
    else {
      return nil
    }
    return (url: url, signature: signature)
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
      let binding = resolveBoundRoutedEndpoint(for: profile)
      let displayProfile =
        binding.map {
          Self.profileWithResolvedActiveEndpoint(profile, activeEndpoint: $0.activeEndpoint)
        } ?? profile
      let isHeld = isServerHeldForRouting(profile.id)
      probes[profile.id] = MultiServerImportServerProbe(
        profile: displayProfile,
        connectionGeneration: binding?.generation ?? fleetConnectionGeneration(for: profile.id),
        isAvailable: binding != nil && !isHeld,
        unavailableReason: binding == nil ? Self.unauthorizedEndpointReason() : nil,
        isHeld: isHeld,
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

  private struct VerifiedMultiServerBinding: Sendable {
    let rawProfile: ServerProfile
    let displayProfile: ServerProfile
    let binding: BoundRoutedEndpoint
  }

  private func resolveAndVerifyMultiServerBinding(
    serverID: UUID,
    expectedProfile: ServerProfile,
    expectedBinding: BoundRoutedEndpoint,
    expectedIsSelected: Bool
  ) async -> VerifiedMultiServerBinding? {
    guard !Task.isCancelled else { return nil }
    guard let liveProfile = profilesByID[serverID],
      !isServerHeldForRouting(serverID),
      (serverID == selectedProfileID) == expectedIsSelected,
      liveProfile.matchesEndpointConfiguration(of: expectedProfile),
      let liveBinding = resolveBoundRoutedEndpoint(for: liveProfile),
      expectedBinding.matches(liveBinding)
    else {
      return nil
    }
    if !expectedIsSelected {
      let monitorOK = await verifyLiveMonitorBinding(
        rawProfile: liveProfile,
        activeEndpoint: liveBinding.activeEndpoint,
        monitorGeneration: liveBinding.monitorGeneration
      )
      guard monitorOK, !Task.isCancelled else { return nil }
      guard let afterProfile = profilesByID[serverID],
        !isServerHeldForRouting(serverID),
        (serverID == selectedProfileID) == expectedIsSelected,
        afterProfile.matchesEndpointConfiguration(of: liveProfile),
        let afterBinding = resolveBoundRoutedEndpoint(for: afterProfile),
        liveBinding.matches(afterBinding)
      else {
        return nil
      }
      return VerifiedMultiServerBinding(
        rawProfile: afterProfile,
        displayProfile: Self.profileWithResolvedActiveEndpoint(
          afterProfile,
          activeEndpoint: afterBinding.activeEndpoint
        ),
        binding: afterBinding
      )
    }
    return VerifiedMultiServerBinding(
      rawProfile: liveProfile,
      displayProfile: Self.profileWithResolvedActiveEndpoint(
        liveProfile,
        activeEndpoint: liveBinding.activeEndpoint
      ),
      binding: liveBinding
    )
  }

  private func markMultiServerImportProbeUnavailable(
    for serverID: UUID,
    profile: ServerProfile,
    generation: UInt64,
    reason: String
  ) {
    fleetBridge.multiServerImportProbes[serverID] = MultiServerImportServerProbe(
      profile: profile,
      connectionGeneration: generation,
      isAvailable: false,
      unavailableReason: reason,
      isHeld: isServerHeldForRouting(serverID),
      baselineIdentity: serverIdentitiesByProfileID[serverID]
    )
    fleetBridge.multiServerImportProbeMonitorGenerations.removeValue(forKey: serverID)
    rebuildMultiServerImportPlan()
  }

  private static func profileWithResolvedActiveEndpoint(
    _ profile: ServerProfile,
    activeEndpoint: ServerEndpoint
  ) -> ServerProfile {
    let isPrimary = activeEndpoint.id == profile.primaryEndpoint.id
    var resolved = profile
    resolved.activeEndpointID = isPrimary ? nil : activeEndpoint.id
    return resolved
  }

  private static func unavailableResolvedServer(
    profile: ServerProfile,
    connectionProfile: ServerProfile,
    generation: UInt64,
    isHeld: Bool,
    reason: String
  ) -> MultiServerImportResolvedServer {
    MultiServerImportResolvedServer(
      profile: profile,
      connectionProfile: connectionProfile,
      connectionGeneration: generation,
      isAvailable: false,
      isHeld: isHeld,
      unavailableReason: reason,
      identitySnapshot: nil,
      backend: nil
    )
  }

  private static func unauthorizedEndpointReason() -> String {
    L10n.string("Server configuration changed during review. Re-run checks.")
  }

  private static func connectionChangedReason() -> String {
    L10n.string("Server configuration changed during review. Re-run checks.")
  }

  private static func nonBlankTrimmed(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func resolvedDownloadDir(
    for profile: ServerProfile,
    source: MultiServerImportSource,
    draft: MultiServerImportTargetDraft?,
    config: MultiServerImportConfig,
    profiles: [ServerProfile],
    heldIDs: Set<UUID>
  ) -> String? {
    let explicitDir =
      draft?.downloadDirOverride.flatMap(nonBlankTrimmed)
      ?? config.defaultDownloadDir.flatMap(nonBlankTrimmed)
    let routedDecision = ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: .interactiveSheet,
        trackerInputs: source.trackerInputs,
        explicitServerID: profile.id,
        explicitDownloadDir: explicitDir,
        enableTrackerProfileRouting: !config.trackerProfilesUnreadable,
        fallbackServer: profile,
        servers: profiles,
        trackerProfiles: config.trackerProfiles,
        trackerProfilesUnreadable: config.trackerProfilesUnreadable,
        hitAndRunPolicy: config.hitAndRunPolicy,
        heldServerIDs: heldIDs
      )
    )
    return routedDecision.plan?.downloadDir ?? explicitDir
  }

  private static func replacingAvailableSpace(
    on probe: MultiServerImportServerProbe,
    with availableSpace: MultiServerImportAvailableSpace
  ) -> MultiServerImportServerProbe {
    MultiServerImportServerProbe(
      profile: probe.profile,
      connectionGeneration: probe.connectionGeneration,
      isAvailable: probe.isAvailable,
      unavailableReason: probe.unavailableReason,
      isHeld: probe.isHeld,
      sessionDownloadDir: probe.sessionDownloadDir,
      isPTSafe: probe.isPTSafe,
      unsafeProtocols: probe.unsafeProtocols,
      availableSpace: availableSpace,
      existingTorrentNamesByHash: probe.existingTorrentNamesByHash,
      inventoryError: probe.inventoryError,
      ambiguousInventoryError: probe.ambiguousInventoryError,
      identitySnapshot: probe.identitySnapshot,
      baselineIdentity: probe.baselineIdentity,
      supportedCategories: probe.supportedCategories,
      categoriesLoaded: probe.categoriesLoaded,
      supportsLabels: probe.supportsLabels
    )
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

    let inventoryProbe = await MultiServerImportCoordinator.probeInventory(
      profile: profile,
      backend: backend,
      source: source,
      session: session,
      cachedSelectedStats: cachedSelectedStats,
      cachedSelectedTorrents: cachedSelectedTorrents,
      timeout: FleetMonitor.defaultRequestTimeout
    )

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
      existingTorrentNamesByHash: inventoryProbe.existingTorrentNamesByHash,
      inventoryError: inventoryProbe.inventoryError,
      ambiguousInventoryError: inventoryProbe.ambiguousInventoryError,
      identitySnapshot: inventoryProbe.identitySnapshot,
      baselineIdentity: baselineIdentity,
      supportedCategories: categories,
      categoriesLoaded: categoriesLoaded,
      supportsLabels: profile.engine != .transmission || session.supportsLabels
    )
  }
}
