import Foundation
import OSLog
import PurePTCore

extension AppState {
  // MARK: - Fleet Overview & Cross-Server Search

  var backendCapabilities: BackendCapabilities {
    selectedProfile.capabilities
  }

  func rebuildProfilesByID() {
    profilesByID = Dictionary(
      profiles.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private func makeActiveServerTelemetry() -> FleetServerTelemetry {
    let profile = selectedProfile
    let isConnected = connectionState.isConnected
    let errorCount =
      cachedDerivedSummary?.errorCount ?? torrents.reduce(0) { $0 + ($1.hasError ? 1 : 0) }
    let lastError = connectionState.errorMessage
    let isPTSafe = sessionConfig?.isPTSafe
    let unsafeProtocols = sessionConfig?.unsafeProtocols ?? []
    let health = FleetServerSnapshot.deriveHealth(
      isMonitoringEnabled: true,
      isConnected: isConnected,
      isPTSafe: isPTSafe,
      errorTorrentCount: errorCount,
      lastErrorMessage: lastError
    )
    return FleetServerTelemetry(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      engine: profile.engine,
      isSelected: true,
      isMonitoringEnabled: true,
      health: health,
      isConnected: isConnected,
      downloadSpeed: sessionStats?.downloadSpeed ?? 0,
      uploadSpeed: sessionStats?.uploadSpeed ?? 0,
      activeTorrentCount: sessionStats?.activeTorrentCount ?? 0,
      totalTorrentCount: max(sessionStats?.torrentCount ?? 0, torrents.count),
      errorTorrentCount: errorCount,
      isPTSafe: isPTSafe,
      unsafeProtocols: unsafeProtocols,
      lastErrorMessage: lastError,
      lastUpdatedAt: lastSuccessfulRefreshAt
    )
  }

  func syncFleetTelemetryCaches() {
    let nextTelemetry = makeActiveServerTelemetry()
    if nextTelemetry != activeServerTelemetry {
      activeServerTelemetry = nextTelemetry
    }

    var connectedCount = 0
    var monitoredCount = 0
    for profile in profiles {
      if profile.id == selectedProfileID {
        monitoredCount += 1
        if nextTelemetry.isConnected {
          connectedCount += 1
        }
      } else if profile.fleetMonitoringEnabled {
        monitoredCount += 1
        if backgroundFleetSnapshots[profile.id]?.isConnected == true {
          connectedCount += 1
        }
      }
    }
    let nextCounts = FleetConnectionCounts(
      connectedServerCount: connectedCount,
      totalServerCount: profiles.count,
      monitoredServerCount: monitoredCount
    )
    if nextCounts != fleetConnectionCounts {
      fleetConnectionCounts = nextCounts
    }
  }

  func invalidateActiveFleetSummaries() {
    cachedActiveFleetSummaries = nil
    activeFleetSummariesGeneration &+= 1
  }

  private func resolvedActiveFleetSummaries() -> [FleetTorrentSummary] {
    if let cached = cachedActiveFleetSummaries {
      return cached
    }
    let summaries = torrents.map(FleetTorrentSummary.init(torrent:))
    cachedActiveFleetSummaries = summaries
    activeFleetSummaryBuildCountForTesting += 1
    return summaries
  }

  var activeServerFleetSnapshot: FleetServerSnapshot {
    let telemetry = activeServerTelemetry
    return FleetServerSnapshot(
      id: telemetry.id,
      profileName: telemetry.profileName,
      displayAddress: telemetry.displayAddress,
      engine: telemetry.engine,
      isSelected: telemetry.isSelected,
      isMonitoringEnabled: telemetry.isMonitoringEnabled,
      health: telemetry.health,
      isConnected: telemetry.isConnected,
      downloadSpeed: telemetry.downloadSpeed,
      uploadSpeed: telemetry.uploadSpeed,
      activeTorrentCount: telemetry.activeTorrentCount,
      totalTorrentCount: telemetry.totalTorrentCount,
      errorTorrentCount: telemetry.errorTorrentCount,
      isPTSafe: telemetry.isPTSafe,
      unsafeProtocols: telemetry.unsafeProtocols,
      lastErrorMessage: telemetry.lastErrorMessage,
      lastUpdatedAt: telemetry.lastUpdatedAt,
      torrentSummaries: resolvedActiveFleetSummaries()
    )
  }

  var fleetSnapshots: [FleetServerSnapshot] {
    profiles.map { profile in
      if profile.id == selectedProfileID {
        return activeServerFleetSnapshot
      }
      if !profile.fleetMonitoringEnabled {
        return FleetServerSnapshot.unmonitored(for: profile, isSelected: false)
      }
      if let cached = backgroundFleetSnapshots[profile.id] {
        return cached
      }
      return FleetServerSnapshot.connecting(for: profile, isSelected: false)
    }
  }

  func fleetSnapshot(for profileID: UUID) -> FleetServerSnapshot? {
    if profileID == selectedProfileID {
      return activeServerFleetSnapshot
    }
    guard let profile = profilesByID[profileID] else { return nil }
    if !profile.fleetMonitoringEnabled {
      return FleetServerSnapshot.unmonitored(for: profile, isSelected: false)
    }
    if let cached = backgroundFleetSnapshots[profileID] {
      return cached
    }
    return FleetServerSnapshot.connecting(for: profile, isSelected: false)
  }

  func fleetTelemetry(for profileID: UUID) -> FleetServerTelemetry? {
    if profileID == selectedProfileID {
      return activeServerTelemetry
    }
    guard let profile = profilesByID[profileID] else { return nil }
    if !profile.fleetMonitoringEnabled {
      return FleetServerTelemetry.unmonitored(for: profile, isSelected: false)
    }
    if let cached = backgroundFleetSnapshots[profileID] {
      return FleetServerTelemetry(snapshot: cached)
    }
    return FleetServerTelemetry.connecting(for: profile, isSelected: false)
  }

  var fleetTelemetryList: [FleetServerTelemetry] {
    profiles.compactMap { fleetTelemetry(for: $0.id) }
  }

  var fleetAggregate: FleetAggregateSummary {
    FleetAggregateSummary.aggregate(from: fleetTelemetryList)
  }

  var hasMonitoredBackgroundServers: Bool {
    profiles.contains { $0.id != selectedProfileID && $0.fleetMonitoringEnabled }
  }

  struct FleetSearchInput: Sendable {
    let revision: UInt64
    let summariesGeneration: UInt64
    let localeIdentifier: String
    let activeProfileID: UUID
    let activeProfileIndex: Int?
    let activeTelemetry: FleetServerTelemetry
    let activeTorrents: [Torrent]?
    let activeSummaries: [FleetTorrentSummary]?
    let otherSnapshots: [FleetServerSnapshot]
    let telemetryList: [FleetServerTelemetry]
    let aggregate: FleetAggregateSummary
    let profileCount: Int
  }

  func makeFleetSearchInput(serverFilterID: UUID? = nil) -> FleetSearchInput {
    let activeTelemetry = activeServerTelemetry
    var activeProfileIndex: Int?
    var otherSnapshots: [FleetServerSnapshot] = []
    otherSnapshots.reserveCapacity(max(0, profiles.count - 1))

    for (index, profile) in profiles.enumerated() {
      if profile.id == selectedProfileID {
        activeProfileIndex = index
        continue
      }
      if !profile.fleetMonitoringEnabled {
        otherSnapshots.append(FleetServerSnapshot.unmonitored(for: profile, isSelected: false))
      } else if let cached = backgroundFleetSnapshots[profile.id] {
        otherSnapshots.append(cached)
      } else {
        otherSnapshots.append(FleetServerSnapshot.connecting(for: profile, isSelected: false))
      }
    }

    let telemetryList = fleetTelemetryList
    let aggregate = FleetAggregateSummary.aggregate(from: telemetryList)
    let needsActiveSummaries = serverFilterID == nil || serverFilterID == selectedProfileID
    let activeSummaries = needsActiveSummaries ? cachedActiveFleetSummaries : []
    let activeTorrents =
      (needsActiveSummaries && cachedActiveFleetSummaries == nil) ? torrents : nil

    return FleetSearchInput(
      revision: fleetSearchRevision,
      summariesGeneration: activeFleetSummariesGeneration,
      localeIdentifier: L10n.currentLocale,
      activeProfileID: selectedProfileID,
      activeProfileIndex: activeProfileIndex,
      activeTelemetry: activeTelemetry,
      activeTorrents: activeTorrents,
      activeSummaries: activeSummaries,
      otherSnapshots: otherSnapshots,
      telemetryList: telemetryList,
      aggregate: aggregate,
      profileCount: profiles.count
    )
  }

  nonisolated static func buildFleetSnapshots(
    from input: FleetSearchInput
  ) -> (snapshots: [FleetServerSnapshot], builtActiveSummaries: [FleetTorrentSummary]?)? {
    guard !Task.isCancelled else { return nil }
    let activeSummaries: [FleetTorrentSummary]
    var builtActiveSummaries: [FleetTorrentSummary]?

    if let prebuilt = input.activeSummaries {
      activeSummaries = prebuilt
    } else if let torrents = input.activeTorrents {
      var built: [FleetTorrentSummary] = []
      built.reserveCapacity(torrents.count)
      for (index, torrent) in torrents.enumerated() {
        if index & 511 == 0 && Task.isCancelled {
          return nil
        }
        built.append(FleetTorrentSummary(torrent: torrent))
      }
      activeSummaries = built
      builtActiveSummaries = built
    } else {
      activeSummaries = []
    }

    guard !Task.isCancelled else { return nil }
    var snapshots = input.otherSnapshots
    if let activeIndex = input.activeProfileIndex {
      let telemetry = input.activeTelemetry
      let activeSnapshot = FleetServerSnapshot(
        id: telemetry.id,
        profileName: telemetry.profileName,
        displayAddress: telemetry.displayAddress,
        engine: telemetry.engine,
        isSelected: telemetry.isSelected,
        isMonitoringEnabled: telemetry.isMonitoringEnabled,
        health: telemetry.health,
        isConnected: telemetry.isConnected,
        downloadSpeed: telemetry.downloadSpeed,
        uploadSpeed: telemetry.uploadSpeed,
        activeTorrentCount: telemetry.activeTorrentCount,
        totalTorrentCount: telemetry.totalTorrentCount,
        errorTorrentCount: telemetry.errorTorrentCount,
        isPTSafe: telemetry.isPTSafe,
        unsafeProtocols: telemetry.unsafeProtocols,
        lastErrorMessage: telemetry.lastErrorMessage,
        lastUpdatedAt: telemetry.lastUpdatedAt,
        torrentSummaries: activeSummaries
      )
      let insertAt = min(activeIndex, snapshots.count)
      snapshots.insert(activeSnapshot, at: insertAt)
    }

    return (snapshots, builtActiveSummaries)
  }

  func cacheActiveFleetSummariesIfCurrent(
    _ summaries: [FleetTorrentSummary],
    revision: UInt64,
    summariesGeneration: UInt64,
    profileID: UUID
  ) {
    guard cachedActiveFleetSummaries == nil,
      fleetSearchRevision == revision,
      activeFleetSummariesGeneration == summariesGeneration,
      selectedProfileID == profileID
    else {
      return
    }
    cachedActiveFleetSummaries = summaries
  }

  func searchFleet(
    query: String,
    serverFilterID: UUID? = nil,
    errorsOnly: Bool = false,
    limit: Int = 100
  ) -> [FleetSearchMatch] {
    FleetSearchEngine.search(
      query: query,
      in: fleetSnapshots,
      serverFilterID: serverFilterID,
      errorsOnly: errorsOnly,
      limit: limit,
      locale: Locale(identifier: L10n.currentLocale)
    )
  }

  func setFleetMonitoringEnabled(_ enabled: Bool, for profileID: UUID) {
    guard var profile = profiles.first(where: { $0.id == profileID }) else { return }
    guard profile.fleetMonitoringEnabled != enabled else { return }
    profile.fleetMonitoringEnabled = enabled
    _ = updateProfile(profile)
  }

  func refreshFleetNow() async {
    guard !isRefreshingFleet else { return }
    isRefreshingFleet = true
    defer { isRefreshingFleet = false }

    await refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    guard !Task.isCancelled else { return }
    await fleetControlTask?.value
    guard !Task.isCancelled else { return }
    let updated = await fleetMonitor.pollAllMonitoredUpdatesOnce(
      profiles: eligibleFleetProfiles(),
      selectedProfileID: selectedProfileID,
      forceSessionFetch: true
    )
    guard !Task.isCancelled else { return }
    for update in updated.values {
      applyBackgroundFleetSnapshotUpdate(update)
    }
  }

  func enforceFleetPTSafeMode(for profileID: UUID) async {
    guard isFleetProfileEligible(profileID) else { return }
    if profileID == selectedProfileID {
      await enforcePTSafeModeNow()
      return
    }
    guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
    let targetToken = profile.fleetConnectionToken
    let priorSequence = lastAppliedFleetSequenceByProfileID[profileID]
    do {
      let updatedConfig = try await fleetMonitor.enforcePTSafeMode(for: profile)
      let cached = await fleetMonitor.cachedSnapshotUpdates()
      guard !Task.isCancelled,
        isFleetProfileEligible(profileID),
        let currentProfile = profiles.first(where: { $0.id == profileID }),
        currentProfile.fleetConnectionToken == targetToken
      else {
        return
      }
      if let update = cached[profileID] {
        applyBackgroundFleetSnapshotUpdate(update)
        // A newer poll can supersede verification while its response is in flight.
        guard let displayed = backgroundFleetSnapshots[profileID],
          displayed.isPTSafe == updatedConfig.isPTSafe,
          displayed.unsafeProtocols == updatedConfig.unsafeProtocols
        else { return }
      } else if lastAppliedFleetSequenceByProfileID[profileID] != priorSequence {
        return
      } else if let existing = backgroundFleetSnapshots[profileID] {
        let updatedHealth = FleetServerSnapshot.deriveHealth(
          isMonitoringEnabled: existing.isMonitoringEnabled,
          isConnected: existing.isConnected,
          isPTSafe: updatedConfig.isPTSafe,
          errorTorrentCount: existing.errorTorrentCount,
          lastErrorMessage: existing.lastErrorMessage
        )
        let updatedSnapshot = FleetServerSnapshot(
          id: existing.id,
          profileName: existing.profileName,
          displayAddress: existing.displayAddress,
          engine: currentProfile.engine,
          isSelected: existing.isSelected,
          isMonitoringEnabled: existing.isMonitoringEnabled,
          health: updatedHealth,
          isConnected: existing.isConnected,
          downloadSpeed: existing.downloadSpeed,
          uploadSpeed: existing.uploadSpeed,
          activeTorrentCount: existing.activeTorrentCount,
          totalTorrentCount: existing.totalTorrentCount,
          errorTorrentCount: existing.errorTorrentCount,
          isPTSafe: updatedConfig.isPTSafe,
          unsafeProtocols: updatedConfig.unsafeProtocols,
          lastErrorMessage: existing.lastErrorMessage,
          lastUpdatedAt: Date(),
          torrentSummaries: existing.torrentSummaries
        )
        if profileID != selectedProfileID && currentProfile.fleetMonitoringEnabled {
          backgroundFleetSnapshots[profileID] = updatedSnapshot
        }
      }
      if updatedConfig.isPTSafe {
        showNotice(
          L10n.format("PT Safe Mode locked on %@.", currentProfile.name),
          style: .success
        )
      } else {
        showNotice(
          L10n.format(
            "Warning: %@ still reports %@ enabled.",
            currentProfile.name,
            updatedConfig.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    } catch {
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      guard !Task.isCancelled,
        isFleetProfileEligible(profileID),
        let currentProfile = profiles.first(where: { $0.id == profileID }),
        currentProfile.fleetConnectionToken == targetToken
      else {
        return
      }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to lock PT Safe Mode on %@: %@", currentProfile.name, redacted),
        style: .error
      )
    }
  }

  func openFleetOverview() {
    pendingJumpTarget = nil
    isFleetOverviewActive = true
  }

  func openServerErrors(for profileID: UUID) {
    pendingJumpTarget = nil
    isFleetOverviewActive = false
    if profileID != selectedProfileID {
      selectProfile(profileID)
    }
    sidebarFilter = .status(.errors)
  }

  func jumpToFleetTorrent(
    profileID: UUID,
    torrentID: TorrentID,
    openInspector: Bool = false
  ) {
    isQuickSwitcherPresented = false
    isFleetOverviewActive = false

    if profileID == selectedProfileID {
      pendingJumpTarget = nil
      selectAndScrollToFleetTorrent(torrentID: torrentID, openInspector: openInspector)
      return
    }

    guard profiles.contains(where: { $0.id == profileID }) else { return }
    selectProfile(profileID)
    pendingJumpTarget = PendingFleetJumpTarget(
      profileID: profileID,
      torrentID: torrentID,
      openInspector: openInspector
    )
  }

  func consumePendingJumpTargetIfReady() {
    guard let target = pendingJumpTarget else { return }
    guard target.profileID == selectedProfileID, hasCompletedFullTorrentSync else { return }
    pendingJumpTarget = nil
    selectAndScrollToFleetTorrent(
      torrentID: target.torrentID,
      openInspector: target.openInspector
    )
  }

  private func selectAndScrollToFleetTorrent(
    torrentID: TorrentID,
    openInspector: Bool
  ) {
    guard torrents.contains(where: { $0.id == torrentID }) else {
      showNotice(
        L10n.string("That torrent is no longer on this server."),
        style: .info
      )
      return
    }
    if !filteredTorrents.contains(where: { $0.id == torrentID }) {
      sidebarFilter = .status(.all)
      if !searchQuery.isEmpty {
        searchQuery = ""
      }
    }
    selectedTorrentIDs = [torrentID]
    selectionAnchorID = torrentID
    selectionFocusID = torrentID
    setKeyboardScrollTarget(torrentID)
    if openInspector {
      isInspectorPresented = true
    }
  }

  func enqueueFleetControl(
    _ operation: @escaping @Sendable (FleetMonitor) async -> Void
  ) {
    let previous = fleetControlTask
    let monitor = fleetMonitor
    fleetControlTask = Task {
      await previous?.value
      await operation(monitor)
    }
  }

  private func isFleetProfileEligible(_ profileID: UUID) -> Bool {
    serverCredentialFailures[profileID] == nil && !restoreSafetyHold.isProfileHeld(profileID)
  }

  private func eligibleFleetProfiles() -> [ServerProfile] {
    profiles.filter { isFleetProfileEligible($0.id) }
  }

  func reconcileFleetMonitor() {
    guard backgroundAutomationEnabled else { return }
    let profilesSnapshot = eligibleFleetProfiles()
    let activeID = selectedProfileID
    let shouldRun = isPollingDesired
    let interval = fleetPollingInterval
    let shouldConfigureCallback = !hasConfiguredFleetMonitorCallback
    if shouldConfigureCallback {
      hasConfiguredFleetMonitorCallback = true
    }
    enqueueFleetControl { [weak self] monitor in
      if shouldConfigureCallback {
        await monitor.setOnSnapshotUpdate { [weak self] update in
          Task { @MainActor [weak self] in
            self?.applyBackgroundFleetSnapshotUpdate(update)
          }
        }
      }
      await monitor.updatePollingInterval(interval)
      await monitor.reconcile(
        profiles: profilesSnapshot,
        selectedProfileID: activeID,
        isRunning: shouldRun
      )
    }
  }

  func setFleetPausedInBackgroundForTesting(_ paused: Bool) async {
    await fleetControlTask?.value
    await fleetMonitor.setPausedInBackground(paused)
  }

  func cachedFleetSnapshotsForTesting() async -> [UUID: FleetServerSnapshot] {
    await fleetControlTask?.value
    return await fleetMonitor.cachedSnapshots()
  }

  private func applyBackgroundFleetSnapshotUpdate(_ update: FleetSnapshotUpdate) {
    let profileID = update.snapshot.id
    guard isFleetProfileEligible(profileID), profileID != selectedProfileID,
      let profile = profiles.first(where: { $0.id == profileID }),
      profile.fleetMonitoringEnabled
    else {
      backgroundFleetSnapshots.removeValue(forKey: profileID)
      return
    }
    guard update.connectionToken == profile.fleetConnectionToken else {
      return
    }
    let lastApplied = lastAppliedFleetSequenceByProfileID[profileID] ?? 0
    guard update.sequence > lastApplied else {
      return
    }
    lastAppliedFleetSequenceByProfileID[profileID] = update.sequence
    backgroundFleetSnapshots[profileID] = update.snapshot
  }
}
