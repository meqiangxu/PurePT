import Foundation
import PurePTCore

private actor FleetBatchBackendCache {
  private struct Entry {
    let token: String
    let generation: UInt64
    let backend: any TorrentBackend
  }

  private var entries: [UUID: Entry] = [:]

  func backend(
    for profile: ServerProfile,
    token: String,
    generation: UInt64,
    transport: any RPCTransport
  ) -> any TorrentBackend {
    if let existing = entries[profile.id],
      existing.token == token,
      existing.generation == generation
    {
      return existing.backend
    }
    let created = TorrentBackendFactory.makeBackend(profile: profile, transport: transport)
    entries[profile.id] = Entry(token: token, generation: generation, backend: created)
    return created
  }
}

extension AppState {
  // MARK: - Cross-Server Batch Actions (#339)

  var isFleetBatchSheetPresented: Bool {
    get { fleetBridge.isFleetBatchSheetPresented }
    set { fleetBridge.isFleetBatchSheetPresented = newValue }
  }

  var activeFleetBatchPreview: FleetBatchPreview? {
    fleetBridge.activeFleetBatchPreview
  }

  var activeFleetBatchResult: FleetBatchExecutionResult? {
    fleetBridge.activeFleetBatchResult
  }

  var isFleetBatchRunning: Bool {
    fleetBridge.isFleetBatchRunning
  }

  var isFleetBatchReconciling: Bool {
    fleetBridge.isFleetBatchReconciling
  }

  var fleetBatchRetryBlockedMessage: String? {
    fleetBridge.fleetBatchRetryBlockedMessage
  }

  /// Freezes explicit `rows` into a server-grouped batch preview and opens the action sheet.
  ///
  /// Never translates an empty selection into an all-torrents action.
  @discardableResult
  func prepareFleetBatchPreview(
    action: FleetBatchActionKind,
    rows: [FleetBrowserRow],
    presentSheet: Bool = true
  ) async -> FleetBatchPreview? {
    guard !rows.isEmpty else {
      showNotice(
        L10n.string("Select at least one torrent to preview a batch action."), style: .info)
      return nil
    }
    guard !fleetBridge.isFleetBatchRunning, !fleetBridge.isFleetBatchReconciling else {
      showNotice(L10n.string("A cross-server batch action is already running."), style: .warning)
      return nil
    }

    fleetBridge.fleetBatchPrepareGeneration &+= 1
    let prepareGen = fleetBridge.fleetBatchPrepareGeneration

    syncFleetConnectionGenerations()
    let now = nowProvider()
    let staleAfter = fleetBrowserStaleThreshold
    let targets = rows.map(FleetBatchTarget.init(row:))
    let servers = makeFleetBatchPreviewContexts(now: now, staleAfter: staleAfter)

    var cooldownsByServer: [UUID: [TorrentID: Int]] = [:]
    if action.checksCooldown {
      let grouped = Dictionary(grouping: targets, by: \.serverID)
      for (serverID, serverTargets) in grouped {
        let partition = await fleetReannounceRateLimiter.partitionAllowed(
          profileID: serverID,
          torrentIDs: serverTargets.map(\.torrentID),
          now: now
        )
        if !partition.skipped.isEmpty {
          cooldownsByServer[serverID] = Dictionary(
            partition.skipped.map { ($0.id, $0.retryAfterSeconds) },
            uniquingKeysWith: { max($0, $1) }
          )
        }
      }
    }

    guard !Task.isCancelled,
      prepareGen == fleetBridge.fleetBatchPrepareGeneration,
      !fleetBridge.isFleetBatchRunning,
      !fleetBridge.isFleetBatchReconciling
    else {
      return nil
    }

    let preview = FleetBatchExecutor.buildPreview(
      action: action,
      targets: targets,
      servers: servers,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerProfilesUnreadable: trackerProfilesUnreadable,
      hasActiveTrackerOverrides: hasActiveTrackerOverrides,
      cooldownRetryAfterByServer: cooldownsByServer,
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: true,
      now: now
    )

    fleetBridge.activeFleetBatchPreview = preview
    fleetBridge.activeFleetBatchResult = nil
    fleetBridge.fleetBatchRetryBlockedMessage = nil
    if presentSheet && (!isAnyModalSheetPresented || fleetBridge.isFleetBatchSheetPresented) {
      fleetBridge.isFleetBatchSheetPresented = true
      requestMainWindowFocus()
    }
    return preview
  }

  /// Executes the currently frozen preview without switching the active server profile.
  @discardableResult
  func applyActiveFleetBatch(
    maxConcurrentServers: Int = 3,
    maxChunkSizePerRequest: Int = 50,
    beforeChunkDispatch: (@Sendable (UUID, [TorrentID]) async -> Void)? = nil
  ) async -> FleetBatchExecutionResult? {
    syncFleetConnectionGenerations()
    guard let preview = fleetBridge.activeFleetBatchPreview,
      preview.canExecute,
      !fleetBridge.isFleetBatchRunning,
      !fleetBridge.isFleetBatchReconciling
    else {
      return nil
    }

    fleetBridge.fleetBatchPrepareGeneration &+= 1
    fleetBridge.isFleetBatchRunning = true
    fleetBridge.fleetBatchRetryBlockedMessage = nil

    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: maxConcurrentServers,
      maxChunkSizePerRequest: maxChunkSizePerRequest,
      requestTimeout: FleetMonitor.defaultRequestTimeout,
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      trackerProfilesUnreadable: trackerProfilesUnreadable
    )
    let dependencies = makeFleetBatchDependencies(beforeChunkDispatch: beforeChunkDispatch)

    let task = Task { @MainActor [weak self] () -> FleetBatchExecutionResult in
      let result = await FleetBatchExecutor.execute(
        preview: preview,
        config: config,
        dependencies: dependencies
      )
      guard let self else { return result }
      self.reloadBatchOperationHistory()
      self.fleetBridge.activeFleetBatchResult = result
      self.fleetBridge.isFleetBatchRunning = false
      self.fleetBridge.fleetBatchExecutionTask = nil
      self.emitFleetBatchCompletionNotice(for: result)
      await self.refreshServersAfterFleetBatch(result)
      return result
    }

    fleetBridge.fleetBatchExecutionTask = task
    return await task.value
  }

  /// Cancels any unsent work in the active cross-server batch execution.
  func cancelActiveFleetBatch() {
    fleetBridge.fleetBatchExecutionTask?.cancel()
  }

  /// Dismisses the batch action sheet without mutating any active server selection.
  func dismissFleetBatchSheet() {
    guard !fleetBridge.isFleetBatchRunning else { return }
    fleetBridge.fleetBatchPrepareGeneration &+= 1
    fleetBridge.fleetBatchReconcileGeneration &+= 1
    fleetBridge.isFleetBatchReconciling = false
    fleetBridge.isFleetBatchSheetPresented = false
    fleetBridge.activeFleetBatchPreview = nil
    fleetBridge.activeFleetBatchResult = nil
    fleetBridge.fleetBatchRetryBlockedMessage = nil
  }

  /// Reconciles uncertain outcomes first and opens a retry preview for confirmed failures only.
  @discardableResult
  func prepareFleetBatchRetryPreview(
    for recordIDs: [UUID],
    presentSheet: Bool = true
  ) async -> FleetBatchRetryPreviewResult {
    guard !fleetBridge.isFleetBatchRunning, !fleetBridge.isFleetBatchReconciling else {
      return .blockedReconciliationRequired(unknownRecordIDs: [])
    }

    let idSet = Set(recordIDs)
    let records = batchOperationRecords.filter { idSet.contains($0.id) }
    guard !records.isEmpty else {
      return .nothingToRetry
    }

    fleetBridge.fleetBatchPrepareGeneration &+= 1
    let prepareGen = fleetBridge.fleetBatchPrepareGeneration
    fleetBridge.fleetBatchReconcileGeneration &+= 1
    let reconcileGen = fleetBridge.fleetBatchReconcileGeneration
    fleetBridge.isFleetBatchReconciling = true
    defer {
      if fleetBridge.fleetBatchReconcileGeneration == reconcileGen {
        fleetBridge.isFleetBatchReconciling = false
      }
    }

    let config = FleetBatchExecutionConfig(
      maxConcurrentServers: 3,
      maxChunkSizePerRequest: 50,
      requestTimeout: FleetMonitor.defaultRequestTimeout,
      ptSafeModeEnabled: ptSafeModeEnabled,
      enforcePTSafeModeIfUnsafe: true,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      trackerProfilesUnreadable: trackerProfilesUnreadable
    )
    let dependencies = makeFleetBatchDependencies(beforeChunkDispatch: nil)
    let outcome = await FleetBatchExecutor.reconcileAndPrepareRetry(
      records: records,
      dependencies: dependencies,
      config: config
    )
    reloadBatchOperationHistory()

    guard !Task.isCancelled,
      prepareGen == fleetBridge.fleetBatchPrepareGeneration,
      !fleetBridge.isFleetBatchRunning
    else {
      return outcome
    }

    switch outcome {
    case .ready(let retryPreview):
      fleetBridge.activeFleetBatchPreview = retryPreview
      fleetBridge.activeFleetBatchResult = nil
      fleetBridge.fleetBatchRetryBlockedMessage = nil
      if presentSheet {
        if isBatchHistorySheetPresented {
          pendingMainWindowSheet = .fleetBatchAction
          isBatchHistorySheetPresented = false
        } else if !isAnyModalSheetPresented || fleetBridge.isFleetBatchSheetPresented {
          fleetBridge.isFleetBatchSheetPresented = true
          requestMainWindowFocus()
        }
      }
    case .blockedReconciliationRequired(let unknownIDs):
      let message = L10n.format(
        "Retry blocked: %lld record(s) still have unconfirmed outcomes. Reconcile them first.",
        unknownIDs.count
      )
      fleetBridge.fleetBatchRetryBlockedMessage = message
      showNotice(message, style: .warning)
    case .nothingToRetry:
      let message = L10n.string("No confirmed failures remain to retry.")
      fleetBridge.fleetBatchRetryBlockedMessage = message
      showNotice(message, style: .info)
    case .unsupportedAction:
      showNotice(L10n.string("This operation cannot be retried here."), style: .info)
    }

    return outcome
  }

  /// Opens the `#338` Operation History sheet from the batch results view.
  func openOperationHistoryFromFleetBatch() {
    guard !fleetBridge.isFleetBatchRunning, !fleetBridge.isFleetBatchReconciling else { return }
    fleetBridge.fleetBatchPrepareGeneration &+= 1
    pendingMainWindowSheet = .batchHistory
    fleetBridge.isFleetBatchSheetPresented = false
    fleetBridge.activeFleetBatchPreview = nil
    fleetBridge.activeFleetBatchResult = nil
    fleetBridge.fleetBatchRetryBlockedMessage = nil
  }

  func invalidateFleetBatchPreviewIfNeeded(for serverID: UUID) {
    let previewReferencesServer =
      fleetBridge.activeFleetBatchPreview?.serverGroups.contains { $0.serverID == serverID }
      ?? false
    fleetBridge.fleetBatchPrepareGeneration &+= 1
    guard !fleetBridge.isFleetBatchRunning, previewReferencesServer else { return }
    fleetBridge.activeFleetBatchPreview = nil
    fleetBridge.activeFleetBatchResult = nil
    fleetBridge.fleetBatchRetryBlockedMessage = nil
    if fleetBridge.isFleetBatchSheetPresented {
      fleetBridge.isFleetBatchSheetPresented = false
      showNotice(L10n.string("Server connection changed"), style: .warning)
    }
  }

  // MARK: - Private Helpers

  private func makeFleetBatchPreviewContexts(
    now: Date,
    staleAfter: TimeInterval
  ) -> [UUID: FleetBatchServerPreviewContext] {
    var contexts: [UUID: FleetBatchServerPreviewContext] = [:]
    contexts.reserveCapacity(profiles.count)

    for profile in profiles {
      let binding = resolvedFleetServerBinding(for: profile)
      let effectiveProfile = binding?.effectiveProfile ?? effectiveConnectionProfile(for: profile)
      let generation = binding?.generation ?? fleetConnectionGeneration(for: profile.id)
      let telemetry = fleetTelemetry(for: profile.id)
      let availability: FleetServerAvailability
      if !isFleetProfileEligible(profile.id) || binding == nil {
        availability = .disconnected
      } else {
        availability =
          telemetry?.availability(now: now, staleAfter: staleAfter)
          ?? (profile.id == selectedProfileID
            ? (connectionState.isConnected ? .live : .disconnected)
            : (profile.fleetMonitoringEnabled ? .connecting : .unmonitored))
      }
      contexts[profile.id] = FleetBatchServerPreviewContext(
        profile: effectiveProfile,
        connectionGeneration: generation,
        availability: availability,
        isPTSafe: telemetry?.isPTSafe,
        unsafeProtocols: telemetry?.unsafeProtocols ?? []
      )
    }

    return contexts
  }

  private func makeFleetBatchDependencies(
    beforeChunkDispatch: (@Sendable (UUID, [TorrentID]) async -> Void)?
  ) -> FleetBatchDependencies {
    let backendCache = FleetBatchBackendCache()
    let fallbackTransport: any RPCTransport = rpcTransport ?? FleetMonitor.defaultSession
    let monitor = fleetMonitor

    return FleetBatchDependencies(
      resolveServer: { [weak self] serverID in
        let resolved = await MainActor.run {
          () -> (
            rawProfile: ServerProfile,
            profile: ServerProfile,
            activeEndpoint: ServerEndpoint,
            connectionToken: String,
            generation: UInt64,
            monitorGeneration: UInt64?,
            isSelected: Bool,
            isAvailable: Bool,
            unavailableReason: FleetBatchSkipReason?,
            activeClient: (any TorrentBackend)?
          )? in
          guard let self else { return nil }
          self.syncFleetConnectionGenerations()
          guard let rawProfile = self.profilesByID[serverID] else { return nil }
          guard let binding = self.resolvedFleetServerBinding(for: rawProfile) else {
            let effective = self.effectiveConnectionProfile(for: rawProfile)
            return (
              rawProfile: rawProfile,
              profile: effective,
              activeEndpoint: rawProfile.activeEndpoint,
              connectionToken: effective.fleetConnectionToken,
              generation: self.fleetConnectionGeneration(for: serverID),
              monitorGeneration: nil,
              isSelected: serverID == self.selectedProfileID,
              isAvailable: false,
              unavailableReason: .serverConnectionChanged,
              activeClient: nil
            )
          }

          guard self.isFleetProfileEligible(serverID) else {
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: serverID == self.selectedProfileID,
              isAvailable: false,
              unavailableReason: .serverDisconnected,
              activeClient: nil
            )
          }

          if serverID == self.selectedProfileID {
            let connected = self.connectionState.isConnected
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: nil,
              isSelected: true,
              isAvailable: connected,
              unavailableReason: connected ? nil : .serverDisconnected,
              activeClient: connected ? self.client : nil
            )
          }

          guard rawProfile.fleetMonitoringEnabled else {
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: false,
              unavailableReason: .serverUnmonitored,
              activeClient: nil
            )
          }

          let now = self.nowProvider()
          let staleAfter = self.fleetBrowserStaleThreshold
          guard let snapshot = self.backgroundFleetSnapshots[serverID] else {
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: false,
              unavailableReason: .serverDisconnected,
              activeClient: nil
            )
          }
          let availability = snapshot.availability(now: now, staleAfter: staleAfter)
          switch availability {
          case .live:
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: true,
              unavailableReason: nil,
              activeClient: nil
            )
          case .stale:
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: false,
              unavailableReason: .serverStale,
              activeClient: nil
            )
          case .unmonitored:
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: false,
              unavailableReason: .serverUnmonitored,
              activeClient: nil
            )
          case .disconnected, .connecting:
            return (
              rawProfile: rawProfile,
              profile: binding.effectiveProfile,
              activeEndpoint: binding.activeEndpoint,
              connectionToken: binding.connectionToken,
              generation: binding.generation,
              monitorGeneration: binding.monitorGeneration,
              isSelected: false,
              isAvailable: false,
              unavailableReason: .serverDisconnected,
              activeClient: nil
            )
          }
        }
        guard let resolved else { return nil }
        let backend: (any TorrentBackend)?
        var isAvailable = resolved.isAvailable
        var unavailableReason = resolved.unavailableReason
        if resolved.isAvailable {
          if resolved.isSelected {
            if let activeClient = resolved.activeClient,
              await activeClient.profileSnapshot.profile.matchesConnection(of: resolved.profile)
            {
              backend = activeClient
            } else {
              // Fail closed instead of constructing a side-channel backend to a mismatched host.
              backend = nil
              isAvailable = false
              unavailableReason = .serverConnectionChanged
            }
          } else {
            if let monitorBinding = await monitor.activeEndpointBinding(for: serverID) {
              let expectedMonitorGen = resolved.monitorGeneration ?? 0
              let matchesMonitor =
                expectedMonitorGen > 0
                && monitorBinding.profile.matchesEndpointConfiguration(of: resolved.rawProfile)
                && monitorBinding.endpoint == resolved.activeEndpoint
                && monitorBinding.generation == expectedMonitorGen
              guard matchesMonitor else {
                return FleetBatchResolvedServer(
                  profile: resolved.profile,
                  connectionToken: resolved.connectionToken,
                  connectionGeneration: resolved.generation,
                  isAvailable: false,
                  unavailableReason: .serverConnectionChanged,
                  backend: nil
                )
              }
            } else if let expectedMonitorGen = resolved.monitorGeneration, expectedMonitorGen > 0 {
              return FleetBatchResolvedServer(
                profile: resolved.profile,
                connectionToken: resolved.connectionToken,
                connectionGeneration: resolved.generation,
                isAvailable: false,
                unavailableReason: .serverConnectionChanged,
                backend: nil
              )
            }
            backend = await backendCache.backend(
              for: resolved.profile,
              token: resolved.connectionToken,
              generation: resolved.generation,
              transport: fallbackTransport
            )
          }
        } else {
          backend = nil
        }
        return FleetBatchResolvedServer(
          profile: resolved.profile,
          connectionToken: resolved.connectionToken,
          connectionGeneration: resolved.generation,
          isAvailable: isAvailable,
          unavailableReason: unavailableReason,
          backend: backend
        )
      },
      logStore: batchOperationLogStore,
      rateLimiter: fleetReannounceRateLimiter,
      nowProvider: nowProvider,
      beforeChunkDispatch: beforeChunkDispatch,
      liveProtectionPolicy: { [weak self] in
        await MainActor.run {
          guard let self else {
            // Return nil so the executor fails closed for all actions when AppState is gone.
            return nil
          }
          return FleetBatchProtectionPolicy(
            ptSafeModeEnabled: self.ptSafeModeEnabled,
            enforcePTSafeModeIfUnsafe: true,
            hitAndRunPolicy: self.hitAndRunPolicy,
            trackerProfiles: self.trackerProfiles,
            trackerProfilesUnreadable: self.trackerProfilesUnreadable
          )
        }
      }
    )
  }

  private func emitFleetBatchCompletionNotice(for result: FleetBatchExecutionResult) {
    let counts = result.totalCounts
    if result.wasCancelled {
      showNotice(
        L10n.format(
          "%@ cancelled: %lld confirmed, %lld skipped, %lld failed, %lld unknown",
          result.action.localizedTitle,
          counts.confirmed,
          counts.skipped,
          counts.failed,
          counts.unknown
        ),
        style: .warning
      )
    } else if counts.unknown > 0 || counts.failed > 0 {
      showNotice(
        L10n.format(
          "%@ finished with issues: %lld confirmed, %lld skipped, %lld failed, %lld unknown",
          result.action.localizedTitle,
          counts.confirmed,
          counts.skipped,
          counts.failed,
          counts.unknown
        ),
        style: .warning
      )
    } else {
      showNotice(
        L10n.format(
          "%@ completed: %lld confirmed, %lld skipped",
          result.action.localizedTitle,
          counts.confirmed,
          counts.skipped
        ),
        style: .success
      )
    }
  }

  private func refreshServersAfterFleetBatch(_ result: FleetBatchExecutionResult) async {
    let confirmedServerIDs = Set(
      result.serverResults
        .filter { $0.counts.confirmed > 0 || $0.counts.unknown > 0 }
        .map(\.serverID)
    )
    guard !confirmedServerIDs.isEmpty else { return }

    if confirmedServerIDs.contains(selectedProfileID) {
      await refresh(forceSessionFetch: false)
    }

    let backgroundTargets = eligibleFleetProfiles().filter {
      $0.id != selectedProfileID && confirmedServerIDs.contains($0.id)
    }
    guard !backgroundTargets.isEmpty else { return }
    let updates = await fleetMonitor.pollAllMonitoredUpdatesOnce(
      profiles: backgroundTargets,
      selectedProfileID: selectedProfileID,
      forceSessionFetch: false
    )
    for update in updates.values {
      applyBackgroundFleetSnapshotUpdate(update)
    }
  }
}
