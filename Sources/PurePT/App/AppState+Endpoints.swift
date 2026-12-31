import Foundation
import PurePTCore

extension AppState {
  func advanceEndpointConfigRevisions(
    from previous: [ServerProfile],
    to current: [ServerProfile]
  ) {
    if previous.count == current.count {
      var allMatchedAtSameIndex = true
      for index in current.indices where previous[index].id != current[index].id {
        allMatchedAtSameIndex = false
        break
      }
      if allMatchedAtSameIndex {
        for index in current.indices {
          if !previous[index].matchesEndpointConfiguration(of: current[index]) {
            endpointConfigRevisionByProfileID[current[index].id, default: 0] &+= 1
          }
        }
        return
      }
    }
    var previousByID: [UUID: ServerProfile] = [:]
    previousByID.reserveCapacity(previous.count)
    for profile in previous {
      previousByID[profile.id] = profile
    }
    var seenIDs: Set<UUID> = []
    seenIDs.reserveCapacity(current.count)
    for profile in current {
      seenIDs.insert(profile.id)
      if let oldProfile = previousByID[profile.id],
        oldProfile.matchesEndpointConfiguration(of: profile)
      {
        continue
      }
      endpointConfigRevisionByProfileID[profile.id, default: 0] &+= 1
    }
    for oldProfile in previous where !seenIDs.contains(oldProfile.id) {
      endpointConfigRevisionByProfileID[oldProfile.id, default: 0] &+= 1
    }
  }

  private func currentAuthorizedFailoverProfile(
    for expectedProfile: ServerProfile,
    epoch: Int,
    refreshGen: UInt64,
    failoverRevision: UInt64
  ) -> ServerProfile? {
    guard epoch == connectionEpoch,
      refreshGen == refreshGeneration,
      selectedProfileID == expectedProfile.id,
      endpointConfigRevisionByProfileID[expectedProfile.id, default: 0] == failoverRevision,
      !restoreSafetyHold.isProfileHeld(expectedProfile.id),
      serverCredentialFailures[expectedProfile.id] == nil,
      let liveProfile = profilesByID[expectedProfile.id]
        ?? profiles.first(where: { $0.id == expectedProfile.id }),
      liveProfile.matchesEndpointConfiguration(of: expectedProfile)
    else {
      return nil
    }
    return liveProfile
  }

  // MARK: - Multi-Address Endpoint Management (#332)

  /// Resolves the effective backend profile targeting the active endpoint and credential policy.
  func effectiveConnectionProfile(for profile: ServerProfile) -> ServerProfile {
    let endpoint = profile.activeEndpoint
    let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
      for: profile,
      to: endpoint
    )
    return profile.profile(using: endpoint, includeStoredCredentials: sendCredentials)
  }

  /// Returns the live active endpoint for `profile`, tracking Fleet failover switches by ID.
  func activeEndpoint(for profile: ServerProfile) -> ServerEndpoint {
    if profile.id == selectedProfileID {
      return profile.activeEndpoint
    }
    guard profile.fleetMonitoringEnabled,
      let monitored = fleetBridge.backgroundFleetActiveEndpoints[profile.id],
      let authorized = EndpointFailoverCoordinator.authorizedEndpoint(
        matching: monitored,
        in: profile,
        currentEndpoint: profile.primaryEndpoint
      )
    else {
      return profile.activeEndpoint
    }
    return authorized
  }

  /// Active redacted display address for `profileID`.
  func activeDisplayAddress(for profileID: UUID) -> String {
    guard let profile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID })
    else {
      return ""
    }
    return SensitiveTextRedactor.redactSensitiveText(activeEndpoint(for: profile).displayAddress)
  }

  /// Returns stored connection records keyed by endpoint UUID for `profileID`.
  func endpointRecords(for profileID: UUID) -> [UUID: ServerEndpointConnectionRecord] {
    endpointRecordsByProfileID[profileID] ?? [:]
  }

  /// Returns the pending identity confirmation request for `profileID`, if any.
  func pendingEndpointConfirmation(for profileID: UUID) -> ServerEndpointSwitchConfirmationRequest?
  {
    pendingEndpointConfirmations[profileID]
  }

  /// Records a connection outcome for one endpoint without exposing secrets.
  func recordEndpointConnection(
    _ record: ServerEndpointConnectionRecord,
    for profileID: UUID
  ) {
    var profileRecords = endpointRecordsByProfileID[profileID] ?? [:]
    profileRecords[record.endpointID] = record
    endpointRecordsByProfileID[profileID] = profileRecords
  }

  /// Adds a normalized, deduplicated alternative endpoint to `profileID`.
  ///
  /// New alternatives always start unapproved with credential forwarding disabled until reviewed.
  @discardableResult
  func addAlternativeEndpoint(
    _ rawEndpoint: ServerEndpoint,
    for profileID: UUID
  ) -> Bool {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return false }
    let profile = profiles[index]
    var candidate = ServerEndpointNormalizer.normalized(rawEndpoint, engine: profile.engine)
    guard !candidate.host.isEmpty, (1...65535).contains(candidate.port),
      candidate.rpcURL(for: profile.engine) != nil
    else {
      return false
    }
    // Fail-closed: new alternative endpoints always require explicit review and approval.
    candidate.isApproved = false
    candidate.allowStoredCredentials = false

    let primaryKey = profile.primaryEndpoint.normalizedEndpointKey(for: profile.engine)
    let candidateKey = candidate.normalizedEndpointKey(for: profile.engine)
    guard candidateKey != primaryKey else { return false }
    guard
      !profile.alternativeEndpoints.contains(where: {
        $0.normalizedEndpointKey(for: profile.engine) == candidateKey
      })
    else {
      return false
    }

    var updated = profile
    updated.alternativeEndpoints.append(candidate)
    profiles[index] = updated
    reconcileFleetMonitor()
    return true
  }

  /// Removes an alternative endpoint from `profileID` and falls back to primary if active.
  func removeAlternativeEndpoint(id endpointID: UUID, for profileID: UUID) {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return }
    var updated = profiles[index]
    let wasActive = updated.activeEndpointID == endpointID
    updated.alternativeEndpoints.removeAll { $0.id == endpointID }
    if wasActive {
      updated.activeEndpointID = nil
    }
    endpointRecordsByProfileID[profileID]?.removeValue(forKey: endpointID)
    if fleetBridge.backgroundFleetActiveEndpoints[profileID]?.id == endpointID {
      fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profileID)
    }
    if pendingEndpointConfirmations[profileID]?.candidateEndpoint.id == endpointID {
      pendingEndpointConfirmations.removeValue(forKey: profileID)
    }
    profiles[index] = updated
    if wasActive && profileID == selectedProfileID {
      switchSelectedProfileEndpoint(to: updated.primaryEndpoint, verifiedIdentity: nil)
    }
    reconcileFleetMonitor()
  }

  /// Reorders an alternative endpoint up or down within the profile's priority list.
  func moveAlternativeEndpoint(id endpointID: UUID, moveUp: Bool, for profileID: UUID) {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }),
      let currentPos = profiles[index].alternativeEndpoints.firstIndex(where: {
        $0.id == endpointID
      })
    else {
      return
    }
    let destination = moveUp ? currentPos - 1 : currentPos + 1
    guard profiles[index].alternativeEndpoints.indices.contains(destination) else { return }
    var updated = profiles[index]
    let element = updated.alternativeEndpoints.remove(at: currentPos)
    updated.alternativeEndpoints.insert(element, at: destination)
    profiles[index] = updated
    reconcileFleetMonitor()
  }

  /// Enables or disables an alternative endpoint without deleting it.
  func setAlternativeEndpointEnabled(
    _ enabled: Bool,
    endpointID: UUID,
    for profileID: UUID
  ) {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }),
      let altIndex = profiles[index].alternativeEndpoints.firstIndex(where: {
        $0.id == endpointID
      })
    else {
      return
    }
    var updated = profiles[index]
    updated.alternativeEndpoints[altIndex].isEnabled = enabled
    let shouldRevertToPrimary = !enabled && updated.activeEndpointID == endpointID
    if shouldRevertToPrimary {
      updated.activeEndpointID = nil
    }
    if !enabled && fleetBridge.backgroundFleetActiveEndpoints[profileID]?.id == endpointID {
      fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profileID)
    }
    if !enabled && pendingEndpointConfirmations[profileID]?.candidateEndpoint.id == endpointID {
      pendingEndpointConfirmations.removeValue(forKey: profileID)
    }
    profiles[index] = updated
    if shouldRevertToPrimary && profileID == selectedProfileID {
      switchSelectedProfileEndpoint(to: updated.primaryEndpoint, verifiedIdentity: nil)
    }
    reconcileFleetMonitor()
  }

  /// Approves or revokes approval for an alternative endpoint, scoping credential forwarding.
  func setAlternativeEndpointApproval(
    _ approved: Bool,
    allowStoredCredentials: Bool = false,
    endpointID: UUID,
    for profileID: UUID
  ) {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }),
      let altIndex = profiles[index].alternativeEndpoints.firstIndex(where: {
        $0.id == endpointID
      })
    else {
      return
    }
    var updated = profiles[index]
    let previousAllowCreds = updated.alternativeEndpoints[altIndex].allowStoredCredentials
    let nextAllowCreds = approved && allowStoredCredentials
    updated.alternativeEndpoints[altIndex].isApproved = approved
    updated.alternativeEndpoints[altIndex].allowStoredCredentials = nextAllowCreds
    let wasActive = updated.activeEndpointID == endpointID
    let shouldRevertToPrimary = !approved && wasActive
    let shouldRebuildActive =
      approved && wasActive && previousAllowCreds != nextAllowCreds
    if shouldRevertToPrimary {
      updated.activeEndpointID = nil
    }
    if !approved && fleetBridge.backgroundFleetActiveEndpoints[profileID]?.id == endpointID {
      fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: profileID)
    }
    if !approved && pendingEndpointConfirmations[profileID]?.candidateEndpoint.id == endpointID {
      pendingEndpointConfirmations.removeValue(forKey: profileID)
    }
    profiles[index] = updated
    if profileID == selectedProfileID {
      if shouldRevertToPrimary {
        switchSelectedProfileEndpoint(to: updated.primaryEndpoint, verifiedIdentity: nil)
      } else if shouldRebuildActive {
        switchSelectedProfileEndpoint(
          to: updated.alternativeEndpoints[altIndex],
          verifiedIdentity: serverIdentitiesByProfileID[profileID]
        )
      }
    }
    reconcileFleetMonitor()
  }

  /// Performs a read-only probe of one endpoint and records its redacted result.
  @discardableResult
  func testEndpoint(
    _ endpoint: ServerEndpoint,
    for profileID: UUID,
    includeStoredCredentials: Bool? = nil
  ) async -> ServerEndpointConnectionRecord {
    guard let profile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID })
    else {
      return ServerEndpointConnectionRecord(
        endpointID: endpoint.id,
        displayAddress: endpoint.displayAddress,
        succeeded: false,
        timestamp: nowProvider(),
        redactedMessage: L10n.string("Server profile not found."),
        failureKind: .other
      )
    }
    isProbingEndpointsForProfileID.insert(profileID)
    defer { isProbingEndpointsForProfileID.remove(profileID) }

    let transport = rpcTransport
    let outcome = await EndpointFailoverCoordinator.probeEndpoint(
      endpoint,
      for: profile,
      includeStoredCredentials: includeStoredCredentials,
      timeout: endpointFailoverPolicy.probeTimeout,
      nowProvider: nowProvider,
      backendFactory: { probeProfile in
        TorrentBackendFactory.makeBackend(profile: probeProfile, transport: transport)
      }
    )
    recordEndpointConnection(outcome.record, for: profileID)
    return outcome.record
  }

  /// Refreshes active endpoint, records, and pending confirmation state from `FleetMonitor`.
  func syncFleetEndpointState(for profileID: UUID) async {
    guard profileID != selectedProfileID,
      let profile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID }),
      profile.fleetMonitoringEnabled
    else {
      return
    }
    let expectedToken = profile.fleetConnectionToken
    let expectedStamp = currentFleetUpdateStamp(for: profileID)
    let update = await fleetMonitor.cachedSnapshotUpdates()[profileID]
    guard !Task.isCancelled,
      profileID != selectedProfileID,
      expectedStamp == currentFleetUpdateStamp(for: profileID),
      let liveProfile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID }),
      liveProfile.fleetMonitoringEnabled,
      liveProfile.fleetConnectionToken == expectedToken
    else {
      return
    }
    guard let update else { return }
    applyBackgroundFleetSnapshotUpdate(update, expectedStamp: expectedStamp)
  }

  /// Manually retries connection for `profileID`, probing the active endpoint first.
  func retryEndpointConnection(for profileID: UUID) async {
    guard !restoreSafetyHold.isProfileHeld(profileID) else {
      if profileID == selectedProfileID {
        connectionState = .disconnected(
          L10n.string("Paused after restore. Review connection settings before reconnecting.")
        )
      }
      return
    }
    guard serverCredentialFailures[profileID] == nil else {
      if let failure = serverCredentialFailures[profileID], profileID == selectedProfileID {
        connectionState = .disconnected(failure.redactedMessage)
      }
      return
    }
    guard let profile = profilesByID[profileID] ?? profiles.first(where: { $0.id == profileID })
    else {
      return
    }
    if profileID == selectedProfileID {
      if serverIdentitiesByProfileID[profile.id] == nil {
        await refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
      } else if profile.hasApprovedAlternativeEndpoints {
        let outcome = await runActiveServerFailover(
          from: profile,
          currentEndpoint: profile.activeEndpoint,
          epoch: connectionEpoch,
          refreshGen: refreshGeneration,
          includeCurrentEndpoint: true,
          prioritizeCurrentEndpoint: true,
          allowWhilePendingConfirmation: true
        )
        if outcome == .notSwitched || outcome == .alreadyProbing {
          await refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
        }
      } else {
        refreshNow()
      }
      return
    }
    guard profile.fleetMonitoringEnabled else { return }
    _ = await fleetMonitor.pollProfileOnce(profile, forceSessionFetch: true)
    await syncFleetEndpointState(for: profileID)
  }

  /// Confirms switching to a pending endpoint whose server identity required user review.
  func confirmPendingEndpointSwitch(for profileID: UUID) {
    guard !restoreSafetyHold.isProfileHeld(profileID) else {
      if profileID == selectedProfileID {
        connectionState = .disconnected(
          L10n.string("Paused after restore. Review connection settings before reconnecting.")
        )
      }
      return
    }
    guard let request = pendingEndpointConfirmations.removeValue(forKey: profileID) else {
      return
    }
    guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return }
    let profile = profiles[index]
    let isPrimary = request.candidateEndpoint.id == profile.primaryEndpoint.id
    let liveEndpoint: ServerEndpoint
    if isPrimary {
      liveEndpoint = profile.primaryEndpoint
    } else if let alternative = profile.alternativeEndpoints.first(where: {
      $0.id == request.candidateEndpoint.id && $0.isEnabled && $0.isApproved
    }) {
      liveEndpoint = alternative
    } else {
      return
    }
    if profileID == selectedProfileID {
      var updated = profile
      updated.activeEndpointID = isPrimary ? nil : liveEndpoint.id
      profiles[index] = updated
      switchSelectedProfileEndpoint(
        to: liveEndpoint,
        verifiedIdentity: request.candidateIdentity
      )
    } else if profile.fleetMonitoringEnabled {
      let confirmationID = request.id
      enqueueFleetControl { [weak self] monitor in
        let update = await monitor.confirmPendingEndpointSwitch(
          for: profileID,
          confirmationID: confirmationID
        )
        await Task { @MainActor [weak self] in
          guard let self else { return }
          if let update {
            self.applyBackgroundFleetSnapshotUpdate(update)
          }
          await self.syncFleetEndpointState(for: profileID)
        }.value
      }
    }
    reconcileFleetMonitor()
  }

  /// Dismisses a pending endpoint identity confirmation request without switching addresses.
  func dismissPendingEndpointSwitch(for profileID: UUID) {
    guard let removed = pendingEndpointConfirmations.removeValue(forKey: profileID) else {
      return
    }
    let confirmationID = removed.id
    fleetBridge.dismissedEndpointConfirmationIDsByProfileID[profileID] = confirmationID
    if profileID != selectedProfileID {
      enqueueFleetControl { monitor in
        await monitor.dismissPendingEndpointSwitch(
          for: profileID,
          confirmationID: confirmationID
        )
      }
    }
  }

  /// Outcome indicator for active-server failover invoked from `refresh`.
  enum ActiveFailoverHandlingResult: Equatable {
    case switched
    case needsConfirmation
    case stopped
    case notSwitched
    case alreadyProbing
    case cancelled
  }

  /// Runs bounded read-only failover for the selected profile on transport failure.
  func runActiveServerFailover(
    from profile: ServerProfile,
    currentEndpoint: ServerEndpoint,
    epoch: Int,
    refreshGen: UInt64,
    includeCurrentEndpoint: Bool = false,
    prioritizeCurrentEndpoint: Bool = false,
    allowWhilePendingConfirmation: Bool = false
  ) async -> ActiveFailoverHandlingResult {
    guard !restoreSafetyHold.isProfileHeld(profile.id) else { return .stopped }
    guard profile.hasApprovedAlternativeEndpoints else { return .notSwitched }
    if !allowWhilePendingConfirmation && pendingEndpointConfirmations[profile.id] != nil {
      return .needsConfirmation
    }
    guard !isProbingEndpointsForProfileID.contains(profile.id) else { return .alreadyProbing }

    isProbingEndpointsForProfileID.insert(profile.id)
    defer { isProbingEndpointsForProfileID.remove(profile.id) }

    let baseline = serverIdentitiesByProfileID[profile.id]
    let policy = endpointFailoverPolicy
    let sleepFn = endpointFailoverSleepHandler
    let nowFn = nowProvider
    let transport = rpcTransport
    let failoverRevision = endpointConfigRevisionByProfileID[profile.id, default: 0]

    let outcome = await EndpointFailoverCoordinator.attemptFailover(
      profile: profile,
      currentEndpoint: currentEndpoint,
      baselineIdentity: baseline,
      policy: policy,
      includeCurrentEndpoint: includeCurrentEndpoint,
      prioritizeCurrentEndpoint: prioritizeCurrentEndpoint,
      sleepHandler: sleepFn,
      isCurrent: { @MainActor [weak self] in
        guard let self else { return false }
        return self.currentAuthorizedFailoverProfile(
          for: profile,
          epoch: epoch,
          refreshGen: refreshGen,
          failoverRevision: failoverRevision
        ) != nil
      },
      currentProfile: { @MainActor [weak self] in
        guard let self else { return nil }
        return self.currentAuthorizedFailoverProfile(
          for: profile,
          epoch: epoch,
          refreshGen: refreshGen,
          failoverRevision: failoverRevision
        )
      },
      nowProvider: nowFn,
      backendFactory: { probeProfile in
        TorrentBackendFactory.makeBackend(profile: probeProfile, transport: transport)
      }
    )

    guard !Task.isCancelled,
      let liveProfile = currentAuthorizedFailoverProfile(
        for: profile,
        epoch: epoch,
        refreshGen: refreshGen,
        failoverRevision: failoverRevision
      )
    else {
      return .cancelled
    }

    switch outcome {
    case .switched(let endpoint, _, _, let identity, _, let records):
      guard
        let liveEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
          matching: endpoint,
          in: liveProfile,
          currentEndpoint: currentEndpoint
        ),
        EndpointFailoverCoordinator.shouldSendStoredCredentials(
          for: liveProfile,
          to: liveEndpoint
        )
          == EndpointFailoverCoordinator.shouldSendStoredCredentials(
            for: profile,
            to: endpoint
          )
      else {
        return .cancelled
      }
      for record in records {
        recordEndpointConnection(record, for: profile.id)
      }
      pendingEndpointConfirmations.removeValue(forKey: profile.id)
      if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
        let isPrimary = liveEndpoint.id == profiles[index].primaryEndpoint.id
        var updated = profiles[index]
        updated.activeEndpointID = isPrimary ? nil : liveEndpoint.id
        profiles[index] = updated
      }
      switchSelectedProfileEndpoint(to: liveEndpoint, verifiedIdentity: identity)
      reconcileFleetMonitor()
      return .switched

    case .needsConfirmation(let request, let records):
      guard
        let liveEndpoint = EndpointFailoverCoordinator.authorizedEndpoint(
          matching: request.candidateEndpoint,
          in: liveProfile,
          currentEndpoint: currentEndpoint
        ),
        EndpointFailoverCoordinator.shouldSendStoredCredentials(
          for: liveProfile,
          to: liveEndpoint
        )
          == EndpointFailoverCoordinator.shouldSendStoredCredentials(
            for: profile,
            to: request.candidateEndpoint
          )
      else {
        return .cancelled
      }
      for record in records {
        recordEndpointConnection(record, for: profile.id)
      }
      pendingEndpointConfirmations[profile.id] = request
      let redactedReason = SensitiveTextRedactor.redactSensitiveText(request.reason)
      sessionConfig = nil
      sessionStats = nil
      resetPortReachability()
      connectionState = .disconnected(redactedReason)
      syncDockTile()
      publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: redactedReason)
      let disconnectPayload = notificationTracker.recordDisconnected(
        profileName: profile.name,
        address: currentEndpoint.displayAddress,
        errorMessage: redactedReason,
        settings: notificationSettings
      )
      if let disconnectPayload {
        await deliverNotifications([disconnectPayload])
      }
      return .needsConfirmation

    case .stopped(_, _, let redactedMessage, let records):
      for record in records {
        recordEndpointConnection(record, for: profile.id)
      }
      sessionConfig = nil
      sessionStats = nil
      resetPortReachability()
      connectionState = .disconnected(redactedMessage)
      syncDockTile()
      publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: redactedMessage)
      let disconnectPayload = notificationTracker.recordDisconnected(
        profileName: profile.name,
        address: currentEndpoint.displayAddress,
        errorMessage: redactedMessage,
        settings: notificationSettings
      )
      if let disconnectPayload {
        await deliverNotifications([disconnectPayload])
      }
      return .stopped

    case .exhausted(let records):
      for record in records {
        recordEndpointConnection(record, for: profile.id)
      }
      return .notSwitched

    case .cancelled:
      return .cancelled
    }
  }

  enum EndpointSafetyVerificationResult {
    case verified
    case retryLater(TimeInterval)
    case stop
    case cancelled
  }

  func endpointSafetyStopMessageIfBlocked(for profileID: UUID) -> String? {
    if restoreSafetyHold.isProfileHeld(profileID) {
      return L10n.string("Paused after restore. Review connection settings before reconnecting.")
    }
    if let failure = serverCredentialFailures[profileID] {
      return failure.redactedMessage
    }
    return nil
  }

  func applyEndpointSafetyStop(redactedMessage: String) {
    sessionConfig = nil
    pollingBackoff.reset()
    currentBackoffDelay = nil
    connectionState = .disconnected(redactedMessage)
    syncDockTile()
    publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: redactedMessage)
  }

  /// Verifies PT Safe Mode after an endpoint switch, requesting bounded retry on transport errors.
  func verifyPTSafeModeForEndpointSwitch(
    activeID: UUID,
    epoch: Int,
    allowRetry: Bool
  ) async -> EndpointSafetyVerificationResult {
    guard !Task.isCancelled, epoch == connectionEpoch, selectedProfileID == activeID else {
      return .cancelled
    }
    if let blocked = endpointSafetyStopMessageIfBlocked(for: activeID) {
      applyEndpointSafetyStop(redactedMessage: blocked)
      return .stop
    }
    let errorBox = NetworkErrorObservation.Box()
    do {
      let verifiedSession = try await NetworkErrorObservation.$current.withValue(errorBox) {
        try await withBoundClient(for: epoch) { boundClient in
          try await DaemonSafetyOperations.verifyOrEnforcePTSafeMode(using: boundClient)
        }
      }
      guard !Task.isCancelled, epoch == connectionEpoch, selectedProfileID == activeID else {
        return .cancelled
      }
      if let blocked = endpointSafetyStopMessageIfBlocked(for: activeID) {
        applyEndpointSafetyStop(redactedMessage: blocked)
        return .stop
      }
      sessionConfigGeneration += 1
      sessionConfig = verifiedSession
      return .verified
    } catch {
      guard !Task.isCancelled, epoch == connectionEpoch, selectedProfileID == activeID else {
        return .cancelled
      }
      if Self.isCancellationError(error) {
        return .cancelled
      }
      if let rpcError = error as? TransmissionRPCError, rpcError == .profileChanged {
        return .cancelled
      }
      recordRPCError(error)
      if lastRPCErrorCategory == .networkError, let rawCode = errorBox.lastURLErrorCode {
        let codeCategory = DiagnosticErrorCategory.classify(
          URLError(URLError.Code(rawValue: rawCode))
        )
        if codeCategory != .networkError && codeCategory != .unknown {
          lastRPCErrorCategory = codeCategory
        }
      }
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      let blocked = endpointSafetyStopMessageIfBlocked(for: activeID)
      let failureKind = EndpointFailureClassification.classify(
        error: error,
        observedURLErrorCode: errorBox.lastURLErrorCode
      )
      guard allowRetry,
        failureKind == .transportFailure,
        isPollingDesired,
        blocked == nil
      else {
        applyEndpointSafetyStop(redactedMessage: blocked ?? redacted)
        return .stop
      }
      sessionConfig = nil
      connectionState = .disconnected(redacted)
      syncDockTile()
      publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: redacted)
      pollingBackoff.recordFailure()
      let retryDelay = pollingBackoff.nextDelay(baseInterval: pollingInterval)
      currentBackoffDelay = retryDelay
      return .retryLater(retryDelay)
    }
  }

  /// Switches the selected profile's active endpoint while keeping history, notifications, and
  /// Fleet identity continuous.
  ///
  /// Invalidates in-flight RPCs, session cookies/IDs, and caches; re-establishes backend binding;
  /// verifies PT Safe Mode before writes; and triggers a fresh full data sync.
  func switchSelectedProfileEndpoint(
    to endpoint: ServerEndpoint,
    verifiedIdentity: ServerIdentitySnapshot?
  ) {
    let nextEpoch = rpcExecutor.advanceConnectionEpoch()
    activeQBitSyncCount = 0
    sessionConfigGeneration += 1
    refreshGeneration += 1
    pollingTask?.cancel()
    pollingTask = nil
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    profileMetadataSyncTask?.cancel()
    profileMetadataSyncTask = nil
    clearInFlightActionsAndOverlays()
    cancelInFlightInspectorDetailsRefresh()
    clearInspectorDetailCaches()
    hasCompletedFullTorrentSync = false
    deltaTicksSinceFullSync = 0
    pendingForceFullSync = true
    pendingForceSessionFetch = true
    lastSuccessfulSyncAt = nil
    lastSyncedSessionState = nil
    sessionConfig = nil
    sessionStats = nil
    pollingBackoff.reset()
    currentBackoffDelay = nil
    resetPortReachability()

    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
      syncFleetTelemetryCaches()
      syncDockTile()
      publishWidgetSnapshotIfNeeded(forceImmediate: true)
      return
    }

    if let verifiedIdentity {
      serverIdentitiesByProfileID[selectedProfileID] = verifiedIdentity
    }
    invalidateBackgroundFleetState(for: selectedProfileID)

    // Preserve transferHistory, notificationTracker baseline, pushEventTracker, and Fleet ID.
    let oldClient = client
    let activeProfile = selectedProfile
    let resolvedEndpoint: ServerEndpoint
    if endpoint.id == activeProfile.primaryEndpoint.id {
      resolvedEndpoint = activeProfile.primaryEndpoint
    } else if let liveAlt = activeProfile.alternativeEndpoints.first(where: { $0.id == endpoint.id }
    ) {
      resolvedEndpoint = liveAlt
    } else {
      resolvedEndpoint = endpoint
    }
    let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
      for: activeProfile,
      to: resolvedEndpoint
    )
    let targetProfile = activeProfile.profile(
      using: resolvedEndpoint,
      includeStoredCredentials: sendCredentials
    )
    client = makeBackend(for: targetProfile)
    connectionState = .connecting
    syncFleetTelemetryCaches()
    syncDockTile()
    publishWidgetSnapshotIfNeeded(forceImmediate: true)

    let activeID = activeProfile.id
    let ptSafeRequired = ptSafeModeEnabled
    let shouldRestartPolling = isPollingDesired
    profileSwitchTask = Task { [weak self] in
      await oldClient.clearSession()
      guard let self, !Task.isCancelled, nextEpoch == self.connectionEpoch else { return }
      guard await self.syncClientProfileIfNeeded(for: nextEpoch) else { return }
      guard !Task.isCancelled, nextEpoch == self.connectionEpoch else { return }
      // Re-verify PT Safe Mode before any writes or pending auto-adds are permitted.
      if ptSafeRequired {
        let verification = await self.verifyPTSafeModeForEndpointSwitch(
          activeID: activeID,
          epoch: nextEpoch,
          allowRetry: shouldRestartPolling
        )
        switch verification {
        case .verified:
          break
        case .retryLater(let delay):
          guard !Task.isCancelled,
            nextEpoch == self.connectionEpoch,
            self.selectedProfileID == activeID,
            self.isPollingDesired
          else {
            return
          }
          self.profileSwitchTask = nil
          self.startPolling(
            initialManualRefresh: false,
            initialDelay: delay,
            requirePTSafeVerificationBeforeRefresh: true
          )
          return
        case .stop, .cancelled:
          return
        }
      }
      if self.selectedProfileID == activeID,
        !Task.isCancelled,
        nextEpoch == self.connectionEpoch
      {
        if shouldRestartPolling {
          guard self.isPollingDesired,
            !self.restoreSafetyHold.isProfileHeld(activeID),
            self.serverCredentialFailures[activeID] == nil
          else {
            return
          }
          self.profileSwitchTask = nil
          self.startPolling(initialManualRefresh: false)
        } else {
          _ = await self.performRefresh(
            forceSessionFetch: true,
            forceFullSync: true,
            isManual: false
          )
        }
      }
    }
  }
}
