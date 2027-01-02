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
    syncFleetConnectionGenerations()
  }

  struct ResolvedFleetServerBinding: Sendable {
    let effectiveProfile: ServerProfile
    let activeEndpoint: ServerEndpoint
    let connectionToken: String
    let generation: UInt64
    let monitorGeneration: UInt64?
  }

  func resolvedFleetServerBinding(for profile: ServerProfile) -> ResolvedFleetServerBinding? {
    let generation = fleetConnectionGeneration(for: profile.id)
    if profile.id == selectedProfileID {
      let endpoint = profile.activeEndpoint
      let effective = effectiveConnectionProfile(for: profile)
      return ResolvedFleetServerBinding(
        effectiveProfile: effective,
        activeEndpoint: endpoint,
        connectionToken: effective.fleetConnectionToken,
        generation: generation,
        monitorGeneration: nil
      )
    }

    if let storedEndpoint = fleetBridge.backgroundFleetActiveEndpoints[profile.id] {
      guard
        let authorized = EndpointFailoverCoordinator.authorizedEndpoint(
          matching: storedEndpoint,
          in: profile,
          currentEndpoint: profile.primaryEndpoint
        )
      else {
        return nil
      }
      let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
        for: profile,
        to: authorized
      )
      let effective = profile.profile(
        using: authorized,
        includeStoredCredentials: sendCredentials
      )
      return ResolvedFleetServerBinding(
        effectiveProfile: effective,
        activeEndpoint: authorized,
        connectionToken: effective.fleetConnectionToken,
        generation: generation,
        monitorGeneration: fleetBridge.backgroundFleetMonitorGenerations[profile.id]
      )
    }

    if let snapshot = backgroundFleetSnapshots[profile.id] {
      let fallbackEndpoint = profile.activeEndpoint
      guard fleetBridge.backgroundFleetMonitorGenerations[profile.id] == nil,
        snapshot.displayAddress == fallbackEndpoint.displayAddress
      else {
        return nil
      }
      let effective = effectiveConnectionProfile(for: profile)
      return ResolvedFleetServerBinding(
        effectiveProfile: effective,
        activeEndpoint: fallbackEndpoint,
        connectionToken: effective.fleetConnectionToken,
        generation: generation,
        monitorGeneration: nil
      )
    }

    let endpoint = profile.activeEndpoint
    let effective = effectiveConnectionProfile(for: profile)
    return ResolvedFleetServerBinding(
      effectiveProfile: effective,
      activeEndpoint: endpoint,
      connectionToken: effective.fleetConnectionToken,
      generation: generation,
      monitorGeneration: nil
    )
  }

  func fleetConnectionGeneration(for profileID: UUID) -> UInt64 {
    if let existing = fleetProfileGenerationByID[profileID] {
      return existing
    }
    return 1
  }

  func syncFleetConnectionGenerations() {
    let activeIDs = Set(profiles.map(\.id))
    for staleID in Array(fleetProfileGenerationByID.keys) where !activeIDs.contains(staleID) {
      fleetProfileGenerationByID.removeValue(forKey: staleID)
      fleetProfileTokenByID.removeValue(forKey: staleID)
      fleetBridge.fleetActiveBindingTokenByID.removeValue(forKey: staleID)
      fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: staleID)
      fleetBridge.backgroundFleetMonitorGenerations.removeValue(forKey: staleID)
      fleetBridge.dismissedEndpointConfirmationIDsByProfileID.removeValue(forKey: staleID)
      pendingEndpointConfirmations.removeValue(forKey: staleID)
      fleetSessionRotationByID.removeValue(forKey: staleID)
      lastAppliedFleetGenerationByProfileID.removeValue(forKey: staleID)
      minAcceptedFleetGenerationByProfileID.removeValue(forKey: staleID)
      pendingFleetResetProfileIDs.remove(staleID)
      lastAppliedFleetSequenceByProfileID.removeValue(forKey: staleID)
      fleetBridge.fleetUpdateStamps.withLock { _ = $0.removeValue(forKey: staleID) }
      invalidateFleetBatchPreviewIfNeeded(for: staleID)
    }

    for profile in profiles {
      let token = profile.fleetConnectionToken
      var bindingChanged = false
      if let previousToken = fleetProfileTokenByID[profile.id] {
        if previousToken != token {
          let nextGen = (fleetProfileGenerationByID[profile.id] ?? 1) &+ 1
          fleetProfileGenerationByID[profile.id] = nextGen == 0 ? 1 : nextGen
          fleetProfileTokenByID[profile.id] = token
          fleetBridge.fleetActiveBindingTokenByID.removeValue(forKey: profile.id)
          fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profile.id)
          fleetBridge.backgroundFleetMonitorGenerations.removeValue(forKey: profile.id)
          fleetBridge.dismissedEndpointConfirmationIDsByProfileID.removeValue(forKey: profile.id)
          if profile.id != selectedProfileID {
            pendingEndpointConfirmations.removeValue(forKey: profile.id)
          }
          fleetSessionRotationByID.removeValue(forKey: profile.id)
          // Keep lastAppliedFleetGeneration monotonic across A -> B -> A edits so pre-edit
          // responses matching tokenA with an older connectionGeneration are rejected.
          let floor = max(
            minAcceptedFleetGenerationByProfileID[profile.id] ?? 0,
            (lastAppliedFleetGenerationByProfileID[profile.id] ?? 0) &+ 1
          )
          minAcceptedFleetGenerationByProfileID[profile.id] = floor
          pendingFleetResetProfileIDs.insert(profile.id)
          backgroundFleetSnapshots.removeValue(forKey: profile.id)
          bindingChanged = true
        }
      } else {
        fleetProfileTokenByID[profile.id] = token
        if fleetProfileGenerationByID[profile.id] == nil {
          fleetProfileGenerationByID[profile.id] = 1
        }
      }

      if profile.id == selectedProfileID {
        let activeToken = effectiveConnectionProfile(for: profile).fleetConnectionToken
        if let previousActiveToken = fleetBridge.fleetActiveBindingTokenByID[profile.id],
          previousActiveToken != activeToken
        {
          if !bindingChanged {
            let nextGen = (fleetProfileGenerationByID[profile.id] ?? 1) &+ 1
            fleetProfileGenerationByID[profile.id] = nextGen == 0 ? 1 : nextGen
            fleetSearchRevision &+= 1
            bindingChanged = true
          }
        }
        fleetBridge.fleetActiveBindingTokenByID[profile.id] = activeToken
      }

      if bindingChanged {
        invalidateFleetBatchPreviewIfNeeded(for: profile.id)
      }
    }
  }

  func noteActiveBackendSessionRotation(_ rotationCount: Int, for profileID: UUID) {
    guard let previous = fleetSessionRotationByID[profileID] else {
      fleetSessionRotationByID[profileID] = rotationCount
      return
    }
    if rotationCount != previous {
      fleetSessionRotationByID[profileID] = rotationCount
      // Only bump when a fallback numeric ID could have been reassigned across daemon restarts.
      if torrents.contains(where: { $0.id.isFallbackTransmissionID }) {
        let nextGen = (fleetProfileGenerationByID[profileID] ?? 1) &+ 1
        fleetProfileGenerationByID[profileID] = nextGen == 0 ? 1 : nextGen
        fleetSearchRevision &+= 1
      }
    }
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
      displayAddress: profile.activeDisplayAddress,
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
      lastUpdatedAt: lastSuccessfulRefreshAt,
      connectionGeneration: fleetConnectionGeneration(for: profile.id)
    )
  }

  func syncFleetTelemetryCaches() {
    syncFleetConnectionGenerations()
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

  var fleetBrowserStaleThreshold: TimeInterval {
    max(FleetServerTelemetry.defaultStaleAfterInterval, fleetPollingInterval * 3.0)
  }

  struct FleetBrowserBuildInput: Sendable {
    let revision: UInt64
    let summariesGeneration: UInt64
    let localeIdentifier: String
    let activeProfileID: UUID
    let activeTelemetry: FleetServerTelemetry
    let activeConnectionToken: String
    let activeConnectionGeneration: UInt64
    let activeTorrents: [Torrent]?
    let activeSummaries: [FleetTorrentSummary]?
    let otherServerInputs: [FleetBrowserServerInput]
    let hitAndRunPolicy: HitAndRunPolicy
    let trackerProfiles: [TrackerProfile]
    let evaluatedAt: Date
    let staleAfter: TimeInterval
  }

  func makeFleetBrowserBuildInput(
    now: Date = Date(),
    staleAfter: TimeInterval? = nil
  ) -> FleetBrowserBuildInput {
    syncFleetConnectionGenerations()
    let threshold = staleAfter ?? fleetBrowserStaleThreshold
    let activeTelemetry = activeServerTelemetry
    let activeBinding = resolvedFleetServerBinding(for: selectedProfile)
    let activeToken =
      activeBinding?.connectionToken
      ?? effectiveConnectionProfile(for: selectedProfile)
      .fleetConnectionToken
    let activeGeneration =
      activeBinding?.generation ?? fleetConnectionGeneration(for: selectedProfileID)

    var otherInputs: [FleetBrowserServerInput] = []
    otherInputs.reserveCapacity(max(0, profiles.count - 1))

    for profile in profiles where profile.id != selectedProfileID {
      let binding = resolvedFleetServerBinding(for: profile)
      let token =
        binding?.connectionToken
        ?? effectiveConnectionProfile(for: profile)
        .fleetConnectionToken
      let generation = binding?.generation ?? fleetConnectionGeneration(for: profile.id)
      let snapshot: FleetServerSnapshot
      if !profile.fleetMonitoringEnabled {
        snapshot = FleetServerSnapshot.unmonitored(
          for: profile,
          isSelected: false,
          connectionGeneration: generation
        )
      } else if let cached = backgroundFleetSnapshots[profile.id] {
        snapshot = cached
      } else {
        snapshot = FleetServerSnapshot.connecting(
          for: profile,
          isSelected: false,
          connectionGeneration: generation
        )
      }
      let availability: FleetServerAvailability
      if profile.fleetMonitoringEnabled && binding == nil {
        availability = .disconnected
      } else {
        availability = snapshot.availability(now: now, staleAfter: threshold)
      }
      otherInputs.append(
        FleetBrowserServerInput(
          snapshot: snapshot,
          connectionToken: token,
          connectionGeneration: generation,
          availability: availability
        )
      )
    }

    let activeSummaries = cachedActiveFleetSummaries
    let activeTorrents = activeSummaries == nil ? torrents : nil

    return FleetBrowserBuildInput(
      revision: fleetSearchRevision,
      summariesGeneration: activeFleetSummariesGeneration,
      localeIdentifier: L10n.currentLocale,
      activeProfileID: selectedProfileID,
      activeTelemetry: activeTelemetry,
      activeConnectionToken: activeToken,
      activeConnectionGeneration: activeGeneration,
      activeTorrents: activeTorrents,
      activeSummaries: activeSummaries,
      otherServerInputs: otherInputs,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      evaluatedAt: now,
      staleAfter: threshold
    )
  }

  nonisolated static func buildFleetBrowserDataset(
    from input: FleetBrowserBuildInput
  ) -> (dataset: FleetBrowserDataset, builtActiveSummaries: [FleetTorrentSummary]?)? {
    guard !Task.isCancelled else { return nil }
    let activeSummaries: [FleetTorrentSummary]
    var builtActiveSummaries: [FleetTorrentSummary]?

    if let prebuilt = input.activeSummaries {
      activeSummaries = prebuilt
    } else if let torrents = input.activeTorrents {
      var built: [FleetTorrentSummary] = []
      built.reserveCapacity(torrents.count)
      for (index, torrent) in torrents.enumerated() {
        if index & 511 == 0 && Task.isCancelled { return nil }
        built.append(FleetTorrentSummary(torrent: torrent))
      }
      activeSummaries = built
      builtActiveSummaries = built
    } else {
      activeSummaries = []
    }

    guard !Task.isCancelled else { return nil }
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
      connectionGeneration: input.activeConnectionGeneration,
      torrentSummaries: activeSummaries
    )
    let activeInput = FleetBrowserServerInput(
      snapshot: activeSnapshot,
      connectionToken: input.activeConnectionToken,
      connectionGeneration: input.activeConnectionGeneration,
      availability: activeSnapshot.availability(
        now: input.evaluatedAt, staleAfter: input.staleAfter)
    )
    var allInputs: [FleetBrowserServerInput] = []
    allInputs.reserveCapacity(input.otherServerInputs.count + 1)
    allInputs.append(activeInput)
    allInputs.append(contentsOf: input.otherServerInputs)

    guard
      let dataset = FleetBrowserEngine.buildDataset(
        from: allInputs,
        hitAndRunPolicy: input.hitAndRunPolicy,
        trackerProfiles: input.trackerProfiles,
        locale: Locale(identifier: input.localeIdentifier)
      )
    else {
      return nil
    }
    return (dataset, builtActiveSummaries)
  }

  func cancelPendingFleetBrowserRowOpen() {
    fleetBridge.fleetRowOpenGeneration &+= 1
    fleetBridge.fleetRowOpenTask?.cancel()
    fleetBridge.fleetRowOpenTask = nil
  }

  func openFleetOverview(tab: FleetOverviewTab? = nil) {
    cancelPendingFleetBrowserRowOpen()
    pendingJumpTarget = nil
    if let tab {
      fleetOverviewTab = tab
    }
    isFleetOverviewActive = true
  }

  func openFleetBrowserRow(_ row: FleetBrowserRow, openInspector: Bool = false) {
    cancelPendingFleetBrowserRowOpen()
    syncFleetConnectionGenerations()
    guard let profile = profiles.first(where: { $0.id == row.serverID }) else {
      showNotice(L10n.string("That server profile is no longer available."), style: .info)
      return
    }
    guard let binding = resolvedFleetServerBinding(for: profile),
      binding.connectionToken == row.connectionToken,
      binding.generation == row.connectionGeneration,
      let authorizedEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: binding.activeEndpoint,
        in: profile,
        currentEndpoint: profile.activeEndpoint
      ),
      authorizedEndpoint == binding.activeEndpoint,
      EndpointFailoverCoordinator.shouldSendStoredCredentials(
        for: profile,
        to: authorizedEndpoint
      )
        == EndpointFailoverCoordinator.shouldSendStoredCredentials(
          for: profile,
          to: binding.activeEndpoint
        )
    else {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }

    if row.serverID == selectedProfileID {
      isQuickSwitcherPresented = false
      isFleetOverviewActive = false
      pendingJumpTarget = nil
      let expectedFallbackName = row.isFallbackID ? row.summary.name : nil
      selectAndScrollToFleetTorrent(
        torrentID: row.summary.id,
        openInspector: openInspector,
        expectedFallbackName: expectedFallbackName
      )
      return
    }

    let needsLiveMonitorCheck =
      (binding.monitorGeneration ?? 0) > 0
      || fleetBridge.backgroundFleetActiveEndpoints[row.serverID] != nil
      || (profile.fleetMonitoringEnabled && backgroundFleetSnapshots[row.serverID] != nil)
    if needsLiveMonitorCheck {
      let handoffGeneration = fleetBridge.fleetRowOpenGeneration
      let startingSelectedID = selectedProfileID
      let startingEpoch = connectionEpoch
      let startingConfigRev = endpointConfigRevisionByProfileID[row.serverID, default: 0]
      let expectedMonitorGen = binding.monitorGeneration
      let expectedSendCreds = EndpointFailoverCoordinator.shouldSendStoredCredentials(
        for: profile,
        to: authorizedEndpoint
      )
      fleetBridge.fleetRowOpenTask = Task { @MainActor [weak self] in
        guard let self else { return }
        await self.completeMonitoredFleetBrowserRowOpen(
          row,
          openInspector: openInspector,
          expectedEndpoint: authorizedEndpoint,
          expectedSendCredentials: expectedSendCreds,
          expectedMonitorGeneration: expectedMonitorGen,
          startingSelectedID: startingSelectedID,
          startingEpoch: startingEpoch,
          startingConfigRev: startingConfigRev,
          handoffGeneration: handoffGeneration
        )
      }
      return
    }

    completeValidatedFleetBrowserRowOpen(
      row,
      openInspector: openInspector,
      authorizedEndpoint: authorizedEndpoint
    )
  }

  private func completeMonitoredFleetBrowserRowOpen(
    _ row: FleetBrowserRow,
    openInspector: Bool,
    expectedEndpoint: ServerEndpoint,
    expectedSendCredentials: Bool,
    expectedMonitorGeneration: UInt64?,
    startingSelectedID: UUID,
    startingEpoch: Int,
    startingConfigRev: UInt64,
    handoffGeneration: UInt64
  ) async {
    let monitorMatches: Bool
    if let liveProfileBefore = profilesByID[row.serverID]
      ?? profiles.first(where: { $0.id == row.serverID })
    {
      monitorMatches = await verifyLiveMonitorBinding(
        rawProfile: liveProfileBefore,
        activeEndpoint: expectedEndpoint,
        monitorGeneration: expectedMonitorGeneration
      )
    } else {
      monitorMatches = false
    }
    guard !Task.isCancelled,
      fleetBridge.fleetRowOpenGeneration == handoffGeneration
    else {
      return
    }
    fleetBridge.fleetRowOpenTask = nil
    guard selectedProfileID == startingSelectedID,
      connectionEpoch == startingEpoch
    else {
      return
    }
    syncFleetConnectionGenerations()
    guard
      let liveProfile = profilesByID[row.serverID]
        ?? profiles.first(where: { $0.id == row.serverID })
    else {
      showNotice(L10n.string("That server profile is no longer available."), style: .info)
      return
    }
    guard monitorMatches,
      endpointConfigRevisionByProfileID[row.serverID, default: 0] == startingConfigRev,
      let liveBinding = resolvedFleetServerBinding(for: liveProfile),
      liveBinding.connectionToken == row.connectionToken,
      liveBinding.generation == row.connectionGeneration,
      liveBinding.monitorGeneration == expectedMonitorGeneration,
      let authorizedEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: liveBinding.activeEndpoint,
        in: liveProfile,
        currentEndpoint: liveProfile.activeEndpoint
      ),
      authorizedEndpoint == expectedEndpoint,
      EndpointFailoverCoordinator.shouldSendStoredCredentials(
        for: liveProfile,
        to: authorizedEndpoint
      ) == expectedSendCredentials
    else {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }
    completeValidatedFleetBrowserRowOpen(
      row,
      openInspector: openInspector,
      authorizedEndpoint: authorizedEndpoint
    )
  }

  private func completeValidatedFleetBrowserRowOpen(
    _ row: FleetBrowserRow,
    openInspector: Bool,
    authorizedEndpoint: ServerEndpoint
  ) {
    guard let index = profiles.firstIndex(where: { $0.id == row.serverID }) else {
      showNotice(L10n.string("That server profile is no longer available."), style: .info)
      return
    }
    let liveProfile = profiles[index]
    guard
      let recheckedEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: authorizedEndpoint,
        in: liveProfile,
        currentEndpoint: liveProfile.activeEndpoint
      ),
      recheckedEndpoint == authorizedEndpoint
    else {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }
    let targetActiveEndpointID: UUID? =
      recheckedEndpoint.id == liveProfile.primaryEndpoint.id ? nil : recheckedEndpoint.id
    let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
      for: liveProfile,
      to: recheckedEndpoint
    )
    let expectedEffectiveProfile = liveProfile.profile(
      using: recheckedEndpoint,
      includeStoredCredentials: sendCredentials
    )
    guard expectedEffectiveProfile.fleetConnectionToken == row.connectionToken else {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }

    let expectedFallbackName = row.isFallbackID ? row.summary.name : nil
    isQuickSwitcherPresented = false
    isFleetOverviewActive = false

    // Carry the verified endpoint into selected-server state before selectProfile discards
    // background monitor bindings and starts the first poll or PT Safe Mode checks.
    if profiles[index].activeEndpointID != targetActiveEndpointID {
      var updated = profiles[index]
      updated.activeEndpointID = targetActiveEndpointID
      profiles[index] = updated
    }
    // Align the active-binding token with the verified row so revisiting a profile on a
    // different endpoint does not spuriously bump its generation before jump consumption.
    fleetBridge.fleetActiveBindingTokenByID[row.serverID] = row.connectionToken
    selectProfile(row.serverID)
    pendingJumpTarget = PendingFleetJumpTarget(
      profileID: row.serverID,
      torrentID: row.summary.id,
      openInspector: openInspector,
      expectedConnectionToken: row.connectionToken,
      expectedConnectionGeneration: row.connectionGeneration,
      expectedFallbackName: expectedFallbackName
    )
  }

  func openServerErrors(for profileID: UUID) {
    cancelPendingFleetBrowserRowOpen()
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
    cancelPendingFleetBrowserRowOpen()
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
    if let expectedToken = target.expectedConnectionToken,
      resolvedFleetServerBinding(for: selectedProfile)?.connectionToken != expectedToken
    {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }
    if let expectedGeneration = target.expectedConnectionGeneration,
      fleetConnectionGeneration(for: selectedProfileID) != expectedGeneration
    {
      showNotice(
        L10n.string("That server connection changed. Refreshing results before opening."),
        style: .info
      )
      return
    }
    selectAndScrollToFleetTorrent(
      torrentID: target.torrentID,
      openInspector: target.openInspector,
      expectedFallbackName: target.expectedFallbackName
    )
  }

  private func selectAndScrollToFleetTorrent(
    torrentID: TorrentID,
    openInspector: Bool,
    expectedFallbackName: String? = nil
  ) {
    guard let matched = torrents.first(where: { $0.id == torrentID }) else {
      showNotice(
        L10n.string("That torrent is no longer on this server."),
        style: .info
      )
      return
    }
    if let expectedFallbackName, torrentID.isFallbackTransmissionID,
      matched.name != expectedFallbackName
    {
      showNotice(
        L10n.string("That numeric torrent ID now refers to a different task."),
        style: .info
      )
      return
    }
    if !filteredTorrents.contains(where: { $0.id == torrentID }) {
      clearHitAndRunForecastFilter()
      clearAskPurePTFilter()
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

  func isFleetProfileEligible(_ profileID: UUID) -> Bool {
    serverCredentialFailures[profileID] == nil && !restoreSafetyHold.isProfileHeld(profileID)
  }

  func eligibleFleetProfiles() -> [ServerProfile] {
    profiles.filter { isFleetProfileEligible($0.id) }
  }

  /// Releases accumulated sparse rate-patch IDs after a full fleet dataset rebuild commits.
  func clearPendingFleetRateChanges() {
    fleetBridge.pendingFleetRateChangedIDs.removeAll()
    fleetBridge.pendingFleetRateRequiresFullPatch = false
  }

  /// Consumes pending sparse volatile changes accumulated since the last rate-patch drain.
  func consumeActiveFleetRatePatches() -> [FleetBrowserRatePatch] {
    if fleetBridge.pendingFleetRateRequiresFullPatch {
      fleetBridge.pendingFleetRateRequiresFullPatch = false
      fleetBridge.pendingFleetRateChangedIDs.removeAll()
      return makeActiveFleetRatePatches(for: nil)
    }
    guard !fleetBridge.pendingFleetRateChangedIDs.isEmpty else {
      return []
    }
    let changedIDs = fleetBridge.pendingFleetRateChangedIDs
    fleetBridge.pendingFleetRateChangedIDs.removeAll(keepingCapacity: true)
    return makeActiveFleetRatePatches(for: changedIDs)
  }

  /// Builds rate patches for `changedIDs` (or all active-server torrents when `nil`).
  func makeActiveFleetRatePatches(for changedIDs: Set<TorrentID>? = nil) -> [FleetBrowserRatePatch]
  {
    let profileID = selectedProfileID
    let generation = fleetConnectionGeneration(for: profileID)
    let cache = resolvedActiveFleetDisambiguatorCache(
      profileID: profileID,
      generation: generation
    )
    var patches: [FleetBrowserRatePatch] = []

    if let changedIDs {
      guard !changedIDs.isEmpty else {
        fleetBridge.activeFleetRatePatchRowCountForTesting = 0
        return []
      }
      patches.reserveCapacity(changedIDs.count)
      if !cache.hasDuplicates {
        for torrentID in changedIDs {
          guard let torrent = torrentsByID[torrentID] else { continue }
          let disambiguator: Int? =
            torrentID.isFallbackTransmissionID
            ? (torrent.transmissionID ?? torrentID.fallbackTransmissionID)
            : nil
          patches.append(
            Self.makeRatePatch(
              profileID: profileID,
              generation: generation,
              torrent: torrent,
              disambiguator: disambiguator
            )
          )
        }
        fleetBridge.activeFleetRatePatchRowCountForTesting = patches.count
        return patches
      }

      var needsRebuild = false
      for torrentID in changedIDs {
        if let entries = cache.duplicateEntriesByTorrentID[torrentID] {
          for entry in entries {
            guard torrents.indices.contains(entry.index),
              torrents[entry.index].id == torrentID
            else {
              needsRebuild = true
              break
            }
            patches.append(
              Self.makeRatePatch(
                profileID: profileID,
                generation: generation,
                torrent: torrents[entry.index],
                disambiguator: entry.disambiguator
              )
            )
          }
          if needsRebuild { break }
        } else if let torrent = torrentsByID[torrentID] {
          let disambiguator: Int? =
            torrentID.isFallbackTransmissionID
            ? (torrent.transmissionID ?? torrentID.fallbackTransmissionID)
            : nil
          patches.append(
            Self.makeRatePatch(
              profileID: profileID,
              generation: generation,
              torrent: torrent,
              disambiguator: disambiguator
            )
          )
        }
      }
      if needsRebuild {
        fleetBridge.cachedActiveFleetDisambiguators = nil
        return makeActiveFleetRatePatches(for: nil)
      }
      fleetBridge.activeFleetRatePatchRowCountForTesting = patches.count
      return patches
    }

    patches.reserveCapacity(torrents.count)
    if !cache.hasDuplicates {
      for torrent in torrents {
        let disambiguator: Int? =
          torrent.id.isFallbackTransmissionID
          ? (torrent.transmissionID ?? torrent.id.fallbackTransmissionID)
          : nil
        patches.append(
          Self.makeRatePatch(
            profileID: profileID,
            generation: generation,
            torrent: torrent,
            disambiguator: disambiguator
          )
        )
      }
    } else {
      for (index, torrent) in torrents.enumerated() {
        let disambiguator: Int?
        if let entries = cache.duplicateEntriesByTorrentID[torrent.id],
          let match = entries.first(where: { $0.index == index })
        {
          disambiguator = match.disambiguator
        } else if torrent.id.isFallbackTransmissionID {
          disambiguator = torrent.transmissionID ?? torrent.id.fallbackTransmissionID
        } else {
          disambiguator = nil
        }
        patches.append(
          Self.makeRatePatch(
            profileID: profileID,
            generation: generation,
            torrent: torrent,
            disambiguator: disambiguator
          )
        )
      }
    }
    fleetBridge.activeFleetRatePatchRowCountForTesting = patches.count
    return patches
  }

  private static func makeRatePatch(
    profileID: UUID,
    generation: UInt64,
    torrent: Torrent,
    disambiguator: Int?
  ) -> FleetBrowserRatePatch {
    let rowID = FleetRowID(
      serverID: profileID,
      connectionGeneration: generation,
      torrentID: torrent.id,
      disambiguator: disambiguator
    )
    let nextPeersConnected: Int? =
      torrent.hasPeerCountEvidence ? max(0, torrent.peersConnected) : nil
    return FleetBrowserRatePatch(
      rowID: rowID,
      rateDownload: torrent.rateDownload,
      rateUpload: torrent.rateUpload,
      percentDone: torrent.displayedProgress,
      peersConnected: .some(nextPeersConnected)
    )
  }

  private func resolvedActiveFleetDisambiguatorCache(
    profileID: UUID,
    generation: UInt64
  ) -> FleetBridgeStore.ActiveFleetDisambiguatorCache {
    let hasDuplicates = torrentsByID.count != torrents.count
    if let cached = fleetBridge.cachedActiveFleetDisambiguators,
      cached.profileID == profileID,
      cached.connectionGeneration == generation,
      cached.torrentCount == torrents.count,
      cached.hasDuplicates == hasDuplicates
    {
      return cached
    }
    fleetBridge.activeFleetDisambiguatorRebuildCountForTesting += 1
    if !hasDuplicates {
      let cache = FleetBridgeStore.ActiveFleetDisambiguatorCache(
        profileID: profileID,
        connectionGeneration: generation,
        torrentCount: torrents.count,
        hasDuplicates: false,
        duplicateEntriesByTorrentID: [:]
      )
      fleetBridge.cachedActiveFleetDisambiguators = cache
      return cache
    }

    var totalCountByTorrentID: [TorrentID: Int] = [:]
    for torrent in torrents {
      totalCountByTorrentID[torrent.id, default: 0] += 1
    }
    var seenCountByTorrentID: [TorrentID: Int] = [:]
    var assignedRowIDs = Set<FleetRowID>()
    var duplicateEntriesByTorrentID:
      [TorrentID: [FleetBridgeStore.ActiveFleetDisambiguatorCache.Entry]] = [:]

    for (index, torrent) in torrents.enumerated() {
      let occurrence = seenCountByTorrentID[torrent.id, default: 0]
      seenCountByTorrentID[torrent.id] = occurrence + 1
      let isDuplicateID = totalCountByTorrentID[torrent.id, default: 0] > 1

      var disambiguator: Int?
      if torrent.id.isFallbackTransmissionID {
        disambiguator = torrent.transmissionID ?? torrent.id.fallbackTransmissionID
      } else if isDuplicateID {
        disambiguator = torrent.transmissionID ?? occurrence
      }

      var rowID = FleetRowID(
        serverID: profileID,
        connectionGeneration: generation,
        torrentID: torrent.id,
        disambiguator: disambiguator
      )
      if assignedRowIDs.contains(rowID) {
        var fallbackIndex = occurrence
        repeat {
          fallbackIndex += 1
          disambiguator = fallbackIndex
          rowID = FleetRowID(
            serverID: profileID,
            connectionGeneration: generation,
            torrentID: torrent.id,
            disambiguator: fallbackIndex
          )
        } while assignedRowIDs.contains(rowID)
      }
      assignedRowIDs.insert(rowID)

      if isDuplicateID || torrent.id.isFallbackTransmissionID {
        duplicateEntriesByTorrentID[torrent.id, default: []].append(
          FleetBridgeStore.ActiveFleetDisambiguatorCache.Entry(
            index: index,
            disambiguator: disambiguator
          )
        )
      }
    }

    let cache = FleetBridgeStore.ActiveFleetDisambiguatorCache(
      profileID: profileID,
      connectionGeneration: generation,
      torrentCount: torrents.count,
      hasDuplicates: true,
      duplicateEntriesByTorrentID: duplicateEntriesByTorrentID
    )
    fleetBridge.cachedActiveFleetDisambiguators = cache
    return cache
  }

  func reconcileFleetMonitor() {
    guard backgroundAutomationEnabled else { return }
    syncFleetConnectionGenerations()
    let profilesSnapshot = eligibleFleetProfiles()
    let activeID = selectedProfileID
    let shouldRun = isPollingDesired
    let interval = fleetPollingInterval
    let resetIDs = pendingFleetResetProfileIDs
    pendingFleetResetProfileIDs.removeAll()
    let shouldConfigureCallback = !hasConfiguredFleetMonitorCallback
    if shouldConfigureCallback {
      hasConfiguredFleetMonitorCallback = true
    }
    let stampLock = fleetBridge.fleetUpdateStamps
    enqueueFleetControl { [weak self] monitor in
      if shouldConfigureCallback {
        await monitor.setOnSnapshotUpdate { [weak self] update in
          let emissionStamp = stampLock.withLock { $0[update.snapshot.id] ?? 0 }
          Task { @MainActor [weak self] in
            self?.applyBackgroundFleetSnapshotUpdate(update, expectedStamp: emissionStamp)
          }
        }
      }
      await monitor.updatePollingInterval(interval)
      await monitor.reconcile(
        profiles: profilesSnapshot,
        selectedProfileID: activeID,
        isRunning: shouldRun,
        resetProfileIDs: resetIDs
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

  func currentFleetUpdateStamp(for profileID: UUID) -> UInt64 {
    fleetBridge.fleetUpdateStamps.withLock { $0[profileID] ?? 0 }
  }

  func invalidateBackgroundFleetState(for profileID: UUID) {
    fleetBridge.fleetUpdateStamps.withLock { stamps in
      let next = (stamps[profileID] ?? 0) &+ 1
      stamps[profileID] = next == 0 ? 1 : next
    }
    let highestSeen = max(
      lastAppliedFleetGenerationByProfileID[profileID] ?? 0,
      fleetBridge.backgroundFleetMonitorGenerations[profileID] ?? 0
    )
    let floor = max(
      minAcceptedFleetGenerationByProfileID[profileID] ?? 0,
      highestSeen &+ 1
    )
    minAcceptedFleetGenerationByProfileID[profileID] = floor
    fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profileID)
    fleetBridge.backgroundFleetMonitorGenerations.removeValue(forKey: profileID)
    fleetBridge.dismissedEndpointConfirmationIDsByProfileID.removeValue(forKey: profileID)
    pendingEndpointConfirmations.removeValue(forKey: profileID)
    pendingFleetResetProfileIDs.insert(profileID)
    backgroundFleetSnapshots.removeValue(forKey: profileID)
  }

  internal func applyBackgroundFleetSnapshotUpdateForTesting(
    _ update: FleetSnapshotUpdate,
    expectedStamp: UInt64? = nil
  ) {
    applyBackgroundFleetSnapshotUpdate(update, expectedStamp: expectedStamp)
  }

  func applyBackgroundFleetSnapshotUpdate(
    _ update: FleetSnapshotUpdate,
    expectedStamp: UInt64? = nil
  ) {
    let profileID = update.snapshot.id
    if let expectedStamp, expectedStamp != currentFleetUpdateStamp(for: profileID) {
      return
    }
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
    let minAcceptedGen = minAcceptedFleetGenerationByProfileID[profileID] ?? 0
    if minAcceptedGen > 0 && update.connectionGeneration < minAcceptedGen {
      return
    }
    let lastAppliedGen = lastAppliedFleetGenerationByProfileID[profileID] ?? 0
    if update.connectionGeneration > 0 && update.connectionGeneration < lastAppliedGen {
      return
    }
    if lastAppliedGen > 0 && update.connectionGeneration == 0 {
      return
    }

    let previousEndpoint = fleetBridge.backgroundFleetActiveEndpoints[profileID]
    let previousMonitorGen = fleetBridge.backgroundFleetMonitorGenerations[profileID] ?? 0
    let previousSnapshot = backgroundFleetSnapshots[profileID]

    let resolvedActiveForConfirmation: ServerEndpoint
    if let nextEndpoint = update.activeEndpoint {
      guard
        let authorizedEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
          matching: nextEndpoint,
          in: profile,
          currentEndpoint: previousEndpoint ?? profile.activeEndpoint
        )
      else {
        return
      }
      let bindingChanged: Bool
      if let previousEndpoint {
        bindingChanged =
          previousEndpoint != authorizedEndpoint
          || (previousMonitorGen > 0 && update.connectionGeneration > previousMonitorGen)
      } else if previousSnapshot != nil {
        bindingChanged =
          authorizedEndpoint != profile.activeEndpoint
          || (previousMonitorGen > 0 && update.connectionGeneration > previousMonitorGen)
      } else {
        bindingChanged = false
      }
      if bindingChanged {
        let nextGen = (fleetProfileGenerationByID[profileID] ?? 1) &+ 1
        fleetProfileGenerationByID[profileID] = nextGen == 0 ? 1 : nextGen
        fleetSearchRevision &+= 1
        invalidateFleetBatchPreviewIfNeeded(for: profileID)
      }
      if fleetBridge.backgroundFleetActiveEndpoints[profileID] != authorizedEndpoint {
        fleetBridge.backgroundFleetActiveEndpoints[profileID] = authorizedEndpoint
      }
      resolvedActiveForConfirmation = authorizedEndpoint
    } else {
      let addressChanged: Bool
      if let previousEndpoint {
        addressChanged = update.snapshot.displayAddress != previousEndpoint.displayAddress
      } else {
        addressChanged = update.snapshot.displayAddress != profile.activeEndpoint.displayAddress
      }
      let genChanged = previousMonitorGen > 0 && update.connectionGeneration > previousMonitorGen
      if addressChanged || genChanged {
        fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profileID)
        let nextGen = (fleetProfileGenerationByID[profileID] ?? 1) &+ 1
        fleetProfileGenerationByID[profileID] = nextGen == 0 ? 1 : nextGen
        fleetSearchRevision &+= 1
        invalidateFleetBatchPreviewIfNeeded(for: profileID)
        resolvedActiveForConfirmation = profile.activeEndpoint
      } else {
        resolvedActiveForConfirmation = previousEndpoint ?? profile.activeEndpoint
      }
    }

    if let endpointState = update.endpointState {
      applyBackgroundFleetEndpointState(
        endpointState,
        for: profileID,
        profile: profile,
        activeEndpoint: resolvedActiveForConfirmation
      )
    }

    if update.connectionGeneration > 0 {
      fleetBridge.backgroundFleetMonitorGenerations[profileID] = update.connectionGeneration
    }
    if update.connectionGeneration > lastAppliedGen {
      lastAppliedFleetGenerationByProfileID[profileID] = update.connectionGeneration
    }
    lastAppliedFleetSequenceByProfileID[profileID] = update.sequence
    backgroundFleetSnapshots[profileID] = update.snapshot
  }

  /// Waits for a background Fleet snapshot for `profileID` matching `predicate`.
  internal func waitForBackgroundFleetSnapshotForTesting(
    for profileID: UUID,
    timeout: Duration = .seconds(30),
    onObserverRegistered: (@MainActor () -> Void)? = nil,
    matching predicate: @MainActor @escaping (FleetServerSnapshot) -> Bool
  ) async -> FleetServerSnapshot? {
    if let existing = backgroundFleetSnapshots[profileID], predicate(existing) {
      return existing
    }
    guard !Task.isCancelled else { return nil }

    let (stream, continuation) = AsyncStream<FleetServerSnapshot>.makeStream()
    let observerID = UUID()
    fleetBridge.backgroundFleetSnapshotObserversForTesting[observerID] = { id, snapshot in
      guard id == profileID, predicate(snapshot) else { return }
      continuation.yield(snapshot)
      continuation.finish()
    }
    onObserverRegistered?()
    defer {
      fleetBridge.backgroundFleetSnapshotObserversForTesting.removeValue(forKey: observerID)
      continuation.finish()
    }

    if let existing = backgroundFleetSnapshots[profileID], predicate(existing) {
      return existing
    }

    return await withTaskGroup(of: FleetServerSnapshot?.self) { group in
      group.addTask {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      continuation.finish()
      return first
    }
  }

  private func applyBackgroundFleetEndpointState(
    _ endpointState: FleetEndpointStateUpdate,
    for profileID: UUID,
    profile: ServerProfile,
    activeEndpoint: ServerEndpoint
  ) {
    let validEndpointIDs = Set(
      [profile.primaryEndpoint.id] + profile.alternativeEndpoints.map(\.id)
    )
    let existingRecords = endpointRecordsByProfileID[profileID] ?? [:]
    var mergedRecords = existingRecords
    for (id, record) in endpointState.records where validEndpointIDs.contains(id) {
      if let existing = mergedRecords[id], existing.timestamp > record.timestamp {
        continue
      }
      mergedRecords[id] = record
    }
    if mergedRecords != existingRecords {
      endpointRecordsByProfileID[profileID] = mergedRecords
    }

    if let pending = endpointState.pendingConfirmation {
      let isDismissed =
        fleetBridge.dismissedEndpointConfirmationIDsByProfileID[profileID] == pending.id
      let authorizedCandidate = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: pending.candidateEndpoint,
        in: profile,
        currentEndpoint: activeEndpoint
      )
      if !isDismissed, pending.profileID == profileID, authorizedCandidate != nil {
        if pendingEndpointConfirmations[profileID] != pending {
          pendingEndpointConfirmations[profileID] = pending
        }
      } else if pendingEndpointConfirmations[profileID] != nil {
        pendingEndpointConfirmations.removeValue(forKey: profileID)
      }
    } else {
      fleetBridge.dismissedEndpointConfirmationIDsByProfileID.removeValue(forKey: profileID)
      if pendingEndpointConfirmations[profileID] != nil {
        pendingEndpointConfirmations.removeValue(forKey: profileID)
      }
    }
  }
}
