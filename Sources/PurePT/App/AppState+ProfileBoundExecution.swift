import Foundation
import OSLog
import PurePTCore

extension AppState {
  /// Returns a cancellation- and epoch-aware freshness predicate for deferred operations.
  func makeCurrentCheck(
    for epoch: Int,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> @MainActor () -> Bool {
    rpcExecutor.makeCurrentCheck(for: epoch, extra: extra)
  }

  /// Returns a submission eligibility guard combining epoch, connection state, and custom checks.
  func makeSubmissionGuard(
    for epoch: Int,
    extra: @escaping @MainActor () -> Bool = { true }
  ) -> TorrentAddCheck {
    rpcExecutor.makeSubmissionGuard(
      for: epoch,
      isConnected: { [weak self] in
        self?.connectionState.isConnected ?? false
      },
      extra: extra
    )
  }

  func syncClientProfileIfNeeded(for epoch: Int) async -> Bool {
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    let baseProfile = selectedProfile
    guard !restoreSafetyHold.isProfileHeld(baseProfile.id) else { return false }
    let targetProfile = effectiveConnectionProfile(for: baseProfile)
    if rpcExecutor.isBindingValid(for: epoch, client: client, selectedProfileID: targetProfile.id),
      let binding = rpcExecutor.syncedClientProfileBinding
    {
      let activeClient = client
      let liveSnapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      if binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
        liveSnapshot.profile.id == binding.expectedProfileID,
        liveSnapshot.epoch == binding.expectedEpoch,
        !Self.connectionOrCredentialsChanged(from: liveSnapshot.profile, to: targetProfile)
      {
        return true
      }
    }

    if client.engineKind != targetProfile.engine {
      client = makeBackend(for: targetProfile)
    }
    let activeClient = client
    let backendID = UInt(bitPattern: ObjectIdentifier(activeClient))
    await activeClient.updateProfile(targetProfile)
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    var snapshot = await activeClient.profileSnapshot
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    if snapshot.profile != targetProfile {
      await activeClient.updateProfile(targetProfile)
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      snapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    }
    guard snapshot.profile.id == targetProfile.id,
      !Self.connectionOrCredentialsChanged(from: snapshot.profile, to: targetProfile)
    else {
      rpcExecutor.invalidateSync()
      return false
    }
    return rpcExecutor.recordSync(
      binding: BackendProfileBinding(
        backendID: backendID,
        expectedProfileID: snapshot.profile.id,
        expectedEpoch: snapshot.epoch
      ),
      epoch: epoch
    )
  }

  func withBoundClient<T: Sendable>(
    for epoch: Int,
    isCurrent: () -> Bool = { true },
    canSubmit: (@Sendable () async -> Bool)? = nil,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    guard !restoreSafetyHold.isProfileHeld(selectedProfileID) else { throw CancellationError() }
    return try await rpcExecutor.execute(
      for: epoch,
      client: client,
      selectedProfileID: selectedProfile.id,
      isCurrent: isCurrent,
      canSubmit: canSubmit,
      operation: operation
    )
  }

  nonisolated static func runBound<T: Sendable>(
    binding: BackendProfileBinding,
    client: any TorrentBackend,
    canSubmit: (@Sendable () async -> Bool)? = nil,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    try await ProfileBoundRPCExecutor.runBound(
      binding: binding,
      client: client,
      canSubmit: canSubmit,
      operation: operation
    )
  }

  /// Returns `true` when `serverID` is held for restore review or credential failures.
  func isServerHeldForRouting(_ serverID: UUID) -> Bool {
    restoreSafetyHold.isProfileHeld(serverID) || serverCredentialFailures[serverID] != nil
  }

  /// Resolves an import routing decision using current app state without switching selection.
  func resolveImportRouting(
    entryPoint: ImportRoutingEntryPoint,
    trackerInputs: [String] = [],
    explicitServerQuery: String? = nil,
    explicitServerID: UUID? = nil,
    explicitDownloadDir: String? = nil,
    explicitCategory: String? = nil,
    explicitLabels: [String] = [],
    explicitPaused: Bool? = nil,
    defaultPaused: Bool = false,
    enableTrackerProfileRouting: Bool = true,
    watchFolderDefaultDir: String? = nil
  ) -> ImportRoutingDecision {
    var knownDirs: [UUID: String] = [:]
    if let dir = sessionConfig?.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines),
      !dir.isEmpty
    {
      knownDirs[selectedProfile.id] = dir
    }
    let heldIDs = Set(
      profiles.filter { isServerHeldForRouting($0.id) }.map(\.id)
    )
    return ImportRoutingResolver.resolve(
      ImportRoutingRequest(
        entryPoint: entryPoint,
        trackerInputs: trackerInputs,
        explicitServerQuery: explicitServerQuery,
        explicitServerID: explicitServerID,
        explicitDownloadDir: explicitDownloadDir,
        explicitCategory: explicitCategory,
        explicitLabels: explicitLabels,
        explicitPaused: explicitPaused,
        defaultPaused: defaultPaused,
        enableTrackerProfileRouting: enableTrackerProfileRouting,
        watchFolderDefaultDir: watchFolderDefaultDir,
        fallbackServer: selectedProfile,
        servers: profiles,
        trackerProfiles: trackerProfiles,
        trackerProfilesUnreadable: trackerProfilesUnreadable,
        hitAndRunPolicy: hitAndRunPolicy,
        sessionDownloadDirsByServerID: knownDirs,
        heldServerIDs: heldIDs,
        categoryCapability: { $0.capabilities.supportsCategories ? .supported : .unsupported }
      )
    )
  }

  private struct BoundRoutedEndpoint: Sendable {
    let effectiveProfile: ServerProfile
    let activeEndpoint: ServerEndpoint
    let connectionToken: String
    let generation: UInt64
    let monitorGeneration: UInt64?
    let sendStoredCredentials: Bool

    func matches(_ other: BoundRoutedEndpoint) -> Bool {
      activeEndpoint == other.activeEndpoint
        && sendStoredCredentials == other.sendStoredCredentials
        && connectionToken == other.connectionToken
        && generation == other.generation
        && monitorGeneration == other.monitorGeneration
        && effectiveProfile.matchesConnection(of: other.effectiveProfile)
    }
  }

  private func resolveBoundRoutedEndpoint(for profile: ServerProfile) -> BoundRoutedEndpoint? {
    guard let fleetBinding = resolvedFleetServerBinding(for: profile) else {
      return nil
    }
    let sendCredentials = EndpointFailoverCoordinator.shouldSendStoredCredentials(
      for: profile,
      to: fleetBinding.activeEndpoint
    )
    return BoundRoutedEndpoint(
      effectiveProfile: fleetBinding.effectiveProfile,
      activeEndpoint: fleetBinding.activeEndpoint,
      connectionToken: fleetBinding.connectionToken,
      generation: fleetBinding.generation,
      monitorGeneration: fleetBinding.monitorGeneration,
      sendStoredCredentials: sendCredentials
    )
  }

  func verifyLiveMonitorBinding(
    rawProfile: ServerProfile,
    activeEndpoint: ServerEndpoint,
    monitorGeneration: UInt64?
  ) async -> Bool {
    guard let expectedMonitorGen = monitorGeneration, expectedMonitorGen > 0 else {
      return await fleetMonitor.activeEndpointBinding(for: rawProfile.id) == nil
    }
    guard let monitorBinding = await fleetMonitor.activeEndpointBinding(for: rawProfile.id) else {
      return false
    }
    return monitorBinding.profile.matchesEndpointConfiguration(of: rawProfile)
      && monitorBinding.endpoint == activeEndpoint
      && monitorBinding.generation == expectedMonitorGen
  }

  private func verifyLiveMonitorBinding(
    _ routedBinding: BoundRoutedEndpoint,
    rawProfile: ServerProfile
  ) async -> Bool {
    guard let expectedMonitorGen = routedBinding.monitorGeneration,
      expectedMonitorGen > 0
    else {
      return true
    }
    return await verifyLiveMonitorBinding(
      rawProfile: rawProfile,
      activeEndpoint: routedBinding.activeEndpoint,
      monitorGeneration: expectedMonitorGen
    )
  }

  /// Queries free disk space on `targetProfile` without switching the globally selected server.
  func getFreeSpace(for targetProfile: ServerProfile, path: String) async throws -> FreeSpaceResult
  {
    if targetProfile.id == selectedProfile.id {
      return try await getFreeSpace(path: path)
    }
    guard !restoreSafetyHold.isProfileHeld(targetProfile.id),
      serverCredentialFailures[targetProfile.id] == nil
    else {
      throw CancellationError()
    }
    guard let liveTarget = profilesByID[targetProfile.id] else {
      throw TransmissionRPCError.profileChanged
    }
    guard let routedBinding = resolveBoundRoutedEndpoint(for: liveTarget),
      await verifyLiveMonitorBinding(routedBinding, rawProfile: liveTarget)
    else {
      throw TransmissionRPCError.profileChanged
    }
    let isolatedClient = makeBackend(for: routedBinding.effectiveProfile)
    let snapshot = await isolatedClient.profileSnapshot
    guard snapshot.profile.id == routedBinding.effectiveProfile.id,
      snapshot.profile.matchesConnection(of: routedBinding.effectiveProfile),
      let afterTarget = profilesByID[liveTarget.id],
      !restoreSafetyHold.isProfileHeld(afterTarget.id),
      serverCredentialFailures[afterTarget.id] == nil,
      let afterBinding = resolveBoundRoutedEndpoint(for: afterTarget),
      routedBinding.matches(afterBinding),
      await verifyLiveMonitorBinding(routedBinding, rawProfile: afterTarget)
    else {
      throw TransmissionRPCError.profileChanged
    }
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(isolatedClient)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
    let check: @Sendable () async -> Bool = { @MainActor [weak self] in
      guard let self, !Task.isCancelled else { return false }
      guard !self.restoreSafetyHold.isProfileHeld(liveTarget.id),
        self.serverCredentialFailures[liveTarget.id] == nil,
        let currentTarget = self.profilesByID[liveTarget.id],
        let currentBinding = self.resolveBoundRoutedEndpoint(for: currentTarget),
        routedBinding.matches(currentBinding)
      else {
        return false
      }
      return await self.verifyLiveMonitorBinding(routedBinding, rawProfile: currentTarget)
    }
    return try await Self.runBound(
      binding: binding,
      client: isolatedClient,
      canSubmit: check
    ) { backend in
      try await backend.getFreeSpace(path: path)
    }
  }

  /// Re-resolves `plan` against live tracker and server state, returning `nil` if still valid or
  /// the fresh decision when tracker match, consent, or destination changed.
  func invalidatedUnattendedRoutingDecision(
    for plan: ImportRoutingPlan,
    entryPoint: ImportRoutingEntryPoint,
    trackerInputs: [String],
    explicitDownloadDir: String? = nil,
    explicitLabels: [String] = [],
    explicitPaused: Bool? = nil,
    defaultPaused: Bool = false,
    watchFolderDefaultDir: String? = nil
  ) -> ImportRoutingDecision? {
    let freshDecision = resolveImportRouting(
      entryPoint: entryPoint,
      trackerInputs: trackerInputs,
      explicitDownloadDir: explicitDownloadDir,
      explicitLabels: explicitLabels,
      explicitPaused: explicitPaused,
      defaultPaused: defaultPaused,
      watchFolderDefaultDir: watchFolderDefaultDir
    )
    return plan.matchesRevalidatedDecision(freshDecision) ? nil : freshDecision
  }

  /// Submits a torrent to the server captured in `plan.binding` without changing global selection.
  func addTorrentRouted(
    plan: ImportRoutingPlan,
    metainfoBase64: String? = nil,
    filenameOrMagnet: String? = nil,
    autoManaged: Bool? = nil,
    filesUnwanted: [Int] = [],
    refreshAfterAdd: Bool = true,
    showSafetyWarning: Bool = true,
    canEnforceSafety: TorrentAddCheck? = nil,
    canSubmit: TorrentAddCheck? = nil,
    isCurrent: @escaping () -> Bool = { true }
  ) async throws -> AddTorrentResult {
    guard isCurrent() else { throw CancellationError() }
    guard let liveProfile = profilesByID[plan.binding.serverID],
      plan.binding.matches(liveProfile: liveProfile),
      !restoreSafetyHold.isProfileHeld(liveProfile.id),
      serverCredentialFailures[liveProfile.id] == nil
    else {
      throw TransmissionRPCError.profileChanged
    }

    func makeBoundGuard(_ inner: TorrentAddCheck?) -> TorrentAddCheck {
      { @MainActor [weak self] in
        guard let self, !Task.isCancelled, isCurrent() else { return false }
        guard let currentLive = self.profilesByID[plan.binding.serverID],
          plan.binding.matches(liveProfile: currentLive),
          !self.restoreSafetyHold.isProfileHeld(currentLive.id),
          self.serverCredentialFailures[currentLive.id] == nil
        else { return false }
        return await inner?() ?? true
      }
    }
    let boundSafetyCheck = makeBoundGuard(canEnforceSafety)
    let boundCheck = makeBoundGuard(canSubmit)

    if liveProfile.id == selectedProfile.id {
      let forwardedSafetyCheck: TorrentAddCheck? =
        canEnforceSafety == nil ? nil : boundSafetyCheck
      if let metainfoBase64 {
        return try await addTorrent(
          metainfoBase64: metainfoBase64,
          downloadDir: plan.downloadDir,
          paused: plan.paused,
          labels: plan.labels,
          category: plan.category,
          autoManaged: autoManaged,
          filesUnwanted: filesUnwanted,
          refreshAfterAdd: refreshAfterAdd,
          showSafetyWarning: showSafetyWarning,
          canEnforceSafety: forwardedSafetyCheck,
          canSubmit: boundCheck,
          isCurrent: isCurrent
        )
      }
      guard let filenameOrMagnet else {
        throw TransmissionRPCError.invalidArgument("Missing torrent source.")
      }
      return try await addTorrent(
        filenameOrMagnet: filenameOrMagnet,
        downloadDir: plan.downloadDir,
        paused: plan.paused,
        labels: plan.labels,
        category: plan.category,
        autoManaged: autoManaged,
        refreshAfterAdd: refreshAfterAdd,
        showSafetyWarning: showSafetyWarning,
        canEnforceSafety: forwardedSafetyCheck,
        canSubmit: boundCheck,
        isCurrent: isCurrent
      )
    }

    // Routed to a non-selected server: bind an isolated backend to the active endpoint and policy.
    guard let initialRoutedBinding = resolveBoundRoutedEndpoint(for: liveProfile),
      await verifyLiveMonitorBinding(initialRoutedBinding, rawProfile: liveProfile)
    else {
      throw TransmissionRPCError.profileChanged
    }
    let matchesCurrentRoutedTarget: @MainActor () -> Bool = { [weak self] in
      guard let self,
        let currentLive = self.profilesByID[plan.binding.serverID],
        plan.binding.matches(liveProfile: currentLive),
        !self.restoreSafetyHold.isProfileHeld(currentLive.id),
        self.serverCredentialFailures[currentLive.id] == nil,
        let currentRoutedBinding = self.resolveBoundRoutedEndpoint(for: currentLive),
        initialRoutedBinding.matches(currentRoutedBinding)
      else {
        return false
      }
      return true
    }
    let matchesLiveRoutedTarget: @MainActor () async -> Bool = { [weak self] in
      guard let self,
        matchesCurrentRoutedTarget(),
        let currentLive = self.profilesByID[plan.binding.serverID]
      else {
        return false
      }
      return await self.verifyLiveMonitorBinding(initialRoutedBinding, rawProfile: currentLive)
    }
    func makeIsolatedBoundGuard(_ inner: TorrentAddCheck?) -> TorrentAddCheck {
      { @MainActor in
        guard !Task.isCancelled, isCurrent(), await matchesLiveRoutedTarget() else { return false }
        return await inner?() ?? true
      }
    }
    let isolatedSafetyCheck = makeIsolatedBoundGuard(canEnforceSafety)
    let isolatedCheck = makeIsolatedBoundGuard(canSubmit)

    let isolatedClient = makeBackend(for: initialRoutedBinding.effectiveProfile)
    let snapshot = await isolatedClient.profileSnapshot
    guard snapshot.profile.id == initialRoutedBinding.effectiveProfile.id,
      snapshot.profile.matchesConnection(of: initialRoutedBinding.effectiveProfile),
      await matchesLiveRoutedTarget()
    else {
      throw TransmissionRPCError.profileChanged
    }
    let rpcBinding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(isolatedClient)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )

    func throwBlockedRoutedAdd(unsafeProtocols: [String]) throws -> Never {
      let error = PTSafeModeGuardError.blockedAdd(unsafeProtocols: unsafeProtocols)
      if showSafetyWarning {
        if unsafeProtocols.isEmpty {
          showNotice(error.errorDescription ?? error.localizedDescription, style: .error)
        } else {
          showNotice(
            L10n.format(
              "Blocked add on %@ because PT Safe Mode could not disable %@",
              SensitiveTextRedactor.redactSensitiveText(liveProfile.name),
              unsafeProtocols.joined(separator: ", ")
            ),
            style: .error
          )
        }
      }
      throw error
    }

    let requestedLabels = TorrentLabelUtility.normalizeList(plan.labels)
    let ptSafeRequired = !plan.paused && ptSafeModeEnabled
    let enforcementCheck = canEnforceSafety == nil ? isolatedCheck : isolatedSafetyCheck
    let targetSession: SessionConfig?
    if ptSafeRequired {
      let verified = try await Self.runBound(binding: rpcBinding, client: isolatedClient) {
        backend in
        try await BackendProfileBinding.withSubmissionCheck(enforcementCheck) {
          try await DaemonSafetyOperations.verifyOrEnforcePTSafeMode(using: backend)
        }
      }
      guard verified.isPTSafe else {
        try throwBlockedRoutedAdd(unsafeProtocols: verified.unsafeProtocols)
      }
      targetSession = verified
    } else if liveProfile.engine == .transmission && !requestedLabels.isEmpty {
      targetSession = try await Self.runBound(binding: rpcBinding, client: isolatedClient) {
        backend in
        try await BackendProfileBinding.withSubmissionCheck(isolatedCheck) {
          try await backend.getSession()
        }
      }
    } else {
      targetSession = nil
    }

    guard isCurrent(), await matchesLiveRoutedTarget() else {
      throw TransmissionRPCError.profileChanged
    }
    guard await isolatedCheck() else {
      throw CancellationError()
    }
    guard isCurrent(),
      await matchesLiveRoutedTarget(),
      let confirmedLive = profilesByID[plan.binding.serverID]
    else {
      throw TransmissionRPCError.profileChanged
    }

    let verifiedPTSafe = targetSession?.isPTSafe == true
    guard plan.paused || !ptSafeModeEnabled || verifiedPTSafe else {
      try throwBlockedRoutedAdd(unsafeProtocols: targetSession?.unsafeProtocols ?? [])
    }

    let blockedByPTSafe = SafetyCheckLatch()
    let submissionCheck: TorrentAddCheck = { @MainActor [weak self] in
      guard await isolatedCheck() else { return false }
      guard let self else { return false }
      if !plan.paused, self.ptSafeModeEnabled, !verifiedPTSafe {
        blockedByPTSafe.markRejected()
        return false
      }
      return true
    }

    let targetSupportsLabels = targetSession?.supportsLabels ?? true
    let targetSupportsLabelsOnAdd = targetSession?.supportsLabelsOnAdd ?? true
    let normalizedLabels = targetSupportsLabels ? requestedLabels : []
    let addLabels = targetSupportsLabelsOnAdd ? normalizedLabels : []
    let pendingLabels = targetSupportsLabelsOnAdd ? [] : normalizedLabels
    let droppedLabels = targetSupportsLabels ? [] : requestedLabels

    let targetSupportsCategories = liveProfile.capabilities.supportsCategories
    let addCategory =
      targetSupportsCategories ? TorrentCategoryUtility.normalizeName(plan.category) : nil
    let addAutoManaged = targetSupportsCategories ? autoManaged : nil
    let intentTorrentID: TorrentID
    let sourceKind: String
    if metainfoBase64 != nil {
      intentTorrentID = BatchOperationSanitizer.makePendingImportTorrentID()
      sourceKind = "routed_metainfo"
    } else if let filenameOrMagnet,
      let magnetID = BatchOperationSanitizer.extractInfoHash(fromMagnet: filenameOrMagnet)
    {
      intentTorrentID = magnetID
      sourceKind = "routed_uri_or_magnet"
    } else {
      intentTorrentID = BatchOperationSanitizer.makePendingImportTorrentID()
      sourceKind = "routed_uri_or_magnet"
    }
    let importDigest = BatchOperationDigest.forImport(
      sourceKind: sourceKind,
      destinationPath: plan.downloadDir
    )
    let intentItem = BatchOperationItem(
      torrentID: intentTorrentID,
      status: .requested,
      evidenceDigest: importDigest,
      updatedAt: nowProvider()
    )
    guard
      let batchRecord = recordBatchIntent(
        profile: confirmedLive,
        kind: .importTorrent,
        items: [intentItem]
      )
    else {
      throw BatchOperationLogError.writeFailed(
        batchHistoryLastError ?? L10n.string("Could not record operation intent.")
      )
    }
    let result: AddTorrentResult
    do {
      result = try await Self.runBound(binding: rpcBinding, client: isolatedClient) { backend in
        if let metainfoBase64 {
          return try await backend.addTorrent(
            metainfoBase64: metainfoBase64,
            downloadDir: plan.downloadDir,
            paused: plan.paused,
            labels: addLabels,
            category: addCategory,
            autoManaged: addAutoManaged,
            filesUnwanted: filesUnwanted,
            canSubmit: submissionCheck
          )
        }
        guard let filenameOrMagnet else {
          throw TransmissionRPCError.invalidArgument("Missing torrent source.")
        }
        return try await backend.addTorrent(
          filenameOrMagnet: filenameOrMagnet,
          downloadDir: plan.downloadDir,
          paused: plan.paused,
          labels: addLabels,
          category: addCategory,
          autoManaged: addAutoManaged,
          canSubmit: submissionCheck
        )
      }
    } catch is CancellationError where blockedByPTSafe.isRejected {
      updateBatchItems(
        recordID: batchRecord.id,
        updates: Self.uniformBatchItemUpdates(
          for: batchRecord,
          status: .failed,
          failureCategory: .ptSafeBlocked
        )
      )
      try throwBlockedRoutedAdd(unsafeProtocols: targetSession?.unsafeProtocols ?? [])
    } catch {
      let classified = Self.classifyBatchOutcome(for: error)
      updateBatchItems(
        recordID: batchRecord.id,
        updates: Self.uniformBatchItemUpdates(
          for: batchRecord,
          status: classified.status,
          failureCategory: classified.failureCategory
        )
      )
      throw error
    }
    updateBatchItems(
      recordID: batchRecord.id,
      updates: Self.uniformBatchItemUpdates(
        for: batchRecord,
        status: result.isDuplicate ? .skipped : .confirmed,
        failureCategory: result.isDuplicate ? .duplicate : nil,
        resolvedTorrentID: result.id
      )
    )

    guard isCurrent() else { throw CancellationError() }
    let displayName = SensitiveTextRedactor.redactSensitiveText(result.name)
    let serverName = SensitiveTextRedactor.redactSensitiveText(liveProfile.name)
    if result.isDuplicate {
      showNotice(
        L10n.format("Already in %@: %@", serverName, displayName),
        style: .warning
      )
    } else if !pendingLabels.isEmpty {
      do {
        let postAddLabelCheck: TorrentAddCheck = { @MainActor in
          guard !Task.isCancelled, isCurrent(), await matchesLiveRoutedTarget() else {
            return false
          }
          return true
        }
        try await Self.runBound(
          binding: rpcBinding,
          client: isolatedClient,
          canSubmit: postAddLabelCheck
        ) { backend in
          try await backend.setTorrentLabels(ids: [result.id], labels: pendingLabels)
        }
        showNotice(L10n.format("Added %@ to %@", displayName, serverName), style: .success)
      } catch {
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        showNotice(
          L10n.format(
            "Added %@ to %@, but failed to assign labels: %@",
            displayName,
            serverName,
            SensitiveTextRedactor.redactSensitiveText(rawDetail)
          ),
          style: .warning
        )
      }
    } else if !droppedLabels.isEmpty {
      let redactedLabels = SensitiveTextRedactor.redactSensitiveText(
        droppedLabels.joined(separator: ", ")
      )
      if let rpcVersion = targetSession?.rpcVersion, rpcVersion > 0 {
        showNotice(
          L10n.format(
            "Added %@ to %@, but labels were skipped (RPC v%lld; requires RPC v16+): %@",
            displayName,
            serverName,
            rpcVersion,
            redactedLabels
          ),
          style: .warning
        )
      } else {
        showNotice(
          L10n.format(
            "Added %@ to %@, but labels were skipped (requires RPC v16+): %@",
            displayName,
            serverName,
            redactedLabels
          ),
          style: .warning
        )
      }
    } else {
      showNotice(L10n.format("Added %@ to %@", displayName, serverName), style: .success)
    }
    return result
  }

  func isDeltaSyncAgeExceeded(at now: Date) -> Bool {
    guard let lastSuccessfulSyncAt else { return true }
    let elapsed = now.timeIntervalSince(lastSuccessfulSyncAt)
    return elapsed > Self.maxDeltaSyncAge || elapsed < 0
  }

  static func isCancellationError(_ error: Error) -> Bool {
    if Task.isCancelled || error is CancellationError {
      return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
  }

  static func isCancellationOrProfileChange(_ error: Error) -> Bool {
    if isCancellationError(error) {
      return true
    }
    if case TransmissionRPCError.profileChanged = error {
      return true
    }
    return false
  }

  static func endpointOrAccountChanged(
    from previous: ServerProfile?,
    to updated: ServerProfile
  ) -> Bool {
    guard let previous else { return false }
    return !previous.matchesEndpoint(of: updated)
      || previous.username != updated.username
      || previous.rpcURL != updated.rpcURL
      || previous.host != updated.host
      || previous.port != updated.port
      || previous.rpcPath != updated.rpcPath
      || previous.useHTTPS != updated.useHTTPS
  }

  static func connectionOrCredentialsChanged(
    from previous: ServerProfile?,
    to updated: ServerProfile
  ) -> Bool {
    guard let previous else { return true }
    return endpointOrAccountChanged(from: previous, to: updated)
      || previous.password != updated.password
  }
}
