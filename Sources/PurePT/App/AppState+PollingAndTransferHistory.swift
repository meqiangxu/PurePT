import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  var totalDownloadSpeed: Int64 {
    guard connectionState.isConnected else { return 0 }
    return sessionStats?.downloadSpeed
      ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateDownload)) }
  }

  var totalUploadSpeed: Int64 {
    guard connectionState.isConnected else { return 0 }
    return sessionStats?.uploadSpeed
      ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateUpload)) }
  }

  var seedingAnalytics: SeedingAnalyticsSnapshot {
    _ = sessionStats
    _ = torrents
    _ = languageMode
    let currentLocale = L10n.currentLocale
    if let cached = cachedSeedingAnalytics,
      cached.locale == currentLocale,
      cached.sessionStats == sessionStats
    {
      return cached.snapshot
    }
    let aggregation: TrackerSeedingAggregation
    if let cachedAgg = cachedSeedingAggregation, cachedAgg.locale == currentLocale {
      aggregation = cachedAgg.aggregation
    } else {
      aggregation = SeedingAnalyticsBuilder.buildAggregation(torrents: torrents)
      cachedSeedingAggregation = CachedSeedingAggregation(
        locale: currentLocale,
        aggregation: aggregation
      )
      seedingAnalyticsRecomputeCountForTesting += 1
    }
    let snapshot = SeedingAnalyticsBuilder.snapshot(
      sessionStats: sessionStats,
      aggregation: aggregation
    )
    cachedSeedingAnalytics = CachedSeedingAnalytics(
      locale: currentLocale,
      sessionStats: sessionStats,
      snapshot: snapshot
    )
    seedingAnalyticsSnapshotCountForTesting += 1
    return snapshot
  }

  func focusTracker(_ host: String) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(host)
    guard !normalized.isEmpty else { return }
    sidebarFilter = .tracker(normalized)
  }

  func focusTorrentInMainWindow(_ torrentID: TorrentID) {
    guard let torrent = torrentsByID[torrentID] else { return }
    sidebarFilter = .status(.all)
    selectedTorrentIDs = [torrent.id]
    selectionAnchorID = torrent.id
    selectionFocusID = torrent.id
    setKeyboardScrollTarget(torrent.id)
  }

  func flushTransferHistory() {
    transferHistoryStore.flush()
    // flushRSSFeeds records the failure for the app before throwing.
    try? flushRSSFeeds()
  }

  func flushRSSFeeds() throws {
    completePreLoadMutationsBeforeFlush()
    let result = Result { try rssFeedStore.flush() }
    // Termination cannot yield to the queued main-actor callback. Only acknowledge an
    // actual submission, never a newer retained edit that failed validation.
    if let generation = pendingRSSWriteGeneration {
      handleRSSPersistCompletion(result, generation: generation)
    }
    try result.get()
  }

  func makeSeedingReportData(
    scope: SeedingExportScope,
    format: SeedingExportFormat
  ) throws -> Data {
    try SeedingReportExporter.exportData(
      scope: scope,
      format: format,
      snapshot: seedingAnalytics,
      torrents: torrents,
      profile: selectedProfile,
      exportedAt: nowProvider()
    )
  }

  @discardableResult
  func exportSeedingReport(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    to destinationURL: URL
  ) -> Bool {
    do {
      let data = try makeSeedingReportData(scope: scope, format: format)
      try data.write(to: destinationURL, options: [.atomic])
      showNotice(
        L10n.format("Exported seeding report to %@", destinationURL.lastPathComponent),
        style: .success
      )
      return true
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not export seeding report: %@", detail),
        style: .error
      )
      return false
    }
  }

  @discardableResult
  func exportSeedingReportAsync(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    to destinationURL: URL
  ) async -> Bool {
    let snapshot = seedingAnalytics
    let currentTorrents = torrents
    let profile = selectedProfile
    let exportedAt = nowProvider()

    do {
      try await Task.detached(priority: .userInitiated) {
        let data = try SeedingReportExporter.exportData(
          scope: scope,
          format: format,
          snapshot: snapshot,
          torrents: currentTorrents,
          profile: profile,
          exportedAt: exportedAt
        )
        try data.write(to: destinationURL, options: [.atomic])
      }.value
      showNotice(
        L10n.format("Exported seeding report to %@", destinationURL.lastPathComponent),
        style: .success
      )
      return true
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not export seeding report: %@", detail),
        style: .error
      )
      return false
    }
  }

  private func clearDisabledQuotaAlertsState() {
    if !activeQuotaAlerts.isEmpty {
      activeQuotaAlerts = []
    }
    quotaAlertsNeedsRecompute = false
    quotaAlertsDeferredByCooldown = false
    lastQuotaAlertsRecomputedAt = nil
  }

  @discardableResult
  func recomputeQuotaAlerts(
    snapshot: SeedingAnalyticsSnapshot? = nil,
    deliverNotifications: Bool
  ) -> [AppNotificationPayload] {
    guard trackerQuotaAlertPolicy.isEnabled else {
      clearDisabledQuotaAlertsState()
      return []
    }
    let resolvedSnapshot = snapshot ?? seedingAnalytics
    let alerts = TrackerQuotaAlertEvaluator.evaluate(
      snapshot: resolvedSnapshot,
      torrents: torrents,
      policy: trackerQuotaAlertPolicy
    )
    if alerts != activeQuotaAlerts {
      activeQuotaAlerts = alerts
    }
    quotaAlertsNeedsRecompute = false
    guard deliverNotifications else { return [] }
    return notificationTracker.processQuotaAlerts(
      alerts,
      profileName: selectedProfile.name,
      settings: notificationSettings
    )
  }

  // MARK: - Polling Lifecycle

  var isUIOccluded: Bool {
    !isMenuBarPopoverVisible && (!isAppActive || isWindowOccluded)
  }

  var isPollingIdle: Bool {
    torrents.allSatisfy { torrent in
      torrent.rateDownload == 0
        && torrent.rateUpload == 0
        && torrent.status != .download
        && torrent.status != .check
    }
  }

  var effectivePollingDelay: TimeInterval {
    pollingBackoff.nextDelay(
      baseInterval: pollingInterval,
      isOccluded: isUIOccluded,
      isIdle: isPollingIdle
    )
  }

  func setMenuBarPopoverVisible(_ visible: Bool) {
    let wasOccluded = isUIOccluded
    isMenuBarPopoverVisible = visible
    if visible && wasOccluded {
      refreshNow()
    }
  }

  private func sleepForEndpointSafetyRetry(_ delay: TimeInterval) async -> Bool {
    do {
      if let handler = endpointSafetyRetrySleepHandlerForTesting {
        try await handler(delay)
      } else {
        try await Task.sleep(nanoseconds: Self.pollingSleepNanoseconds(for: delay))
      }
      return !Task.isCancelled
    } catch {
      return false
    }
  }

  private func waitForPTSafeModeVerificationBeforePolling(
    profileID: UUID,
    epoch: Int,
    initialDelay: TimeInterval?
  ) async -> Bool {
    var safetyDelay = initialDelay
    while !Task.isCancelled, epoch == connectionEpoch {
      if let sleepDuration = safetyDelay {
        guard await sleepForEndpointSafetyRetry(sleepDuration) else { return false }
        guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      }
      if pausePollingInBackground && !isAppActive {
        safetyDelay = effectivePollingDelay
        continue
      }
      guard selectedProfileID == profileID else {
        return false
      }
      guard isPollingDesired else {
        pollingBackoff.reset()
        currentBackoffDelay = nil
        return false
      }
      if let blocked = endpointSafetyStopMessageIfBlocked(for: profileID) {
        applyEndpointSafetyStop(redactedMessage: blocked)
        return false
      }
      if !ptSafeModeEnabled {
        return true
      }
      guard await syncClientProfileIfNeeded(for: epoch) else {
        if !Task.isCancelled, epoch == connectionEpoch, selectedProfileID == profileID {
          if let blocked = endpointSafetyStopMessageIfBlocked(for: profileID) {
            applyEndpointSafetyStop(redactedMessage: blocked)
          } else {
            sessionConfig = nil
            pollingBackoff.reset()
            currentBackoffDelay = nil
          }
        }
        return false
      }
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      switch await verifyPTSafeModeForEndpointSwitch(
        activeID: profileID,
        epoch: epoch,
        allowRetry: true
      ) {
      case .verified:
        return true
      case .retryLater(let delay):
        safetyDelay = delay
      case .stop, .cancelled:
        return false
      }
    }
    return false
  }

  func startPolling(
    initialManualRefresh: Bool = false,
    initialDelay: TimeInterval? = nil,
    requirePTSafeVerificationBeforeRefresh: Bool = false
  ) {
    isPollingDesired = true
    reconcileFleetMonitor()
    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      profileSwitchTask?.cancel()
      profileSwitchTask = nil
      pollingTask?.cancel()
      pollingTask = nil
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
      return
    }
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    pollingTask?.cancel()
    let expectedEpoch = connectionEpoch
    let expectedProfileID = selectedProfileID
    pollingTask = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      if requirePTSafeVerificationBeforeRefresh {
        let verified = await self.waitForPTSafeModeVerificationBeforePolling(
          profileID: expectedProfileID,
          epoch: expectedEpoch,
          initialDelay: initialDelay
        )
        guard verified, !Task.isCancelled, expectedEpoch == self.connectionEpoch else {
          if !Task.isCancelled && expectedEpoch == self.connectionEpoch {
            self.pollingTask = nil
          }
          return
        }
      } else if let initialDelay {
        guard await self.sleepForEndpointSafetyRetry(initialDelay),
          !Task.isCancelled,
          expectedEpoch == self.connectionEpoch
        else {
          if !Task.isCancelled && expectedEpoch == self.connectionEpoch {
            self.pollingTask = nil
          }
          return
        }
      }
      await self.refresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: initialManualRefresh
      )

      while !Task.isCancelled {
        let sleepDuration = self.effectivePollingDelay
        try? await Task.sleep(nanoseconds: Self.pollingSleepNanoseconds(for: sleepDuration))
        if Task.isCancelled { break }
        if self.pausePollingInBackground && !self.isAppActive {
          continue
        }
        await self.refresh(forceSessionFetch: false, isManual: false)
      }
    }
  }

  func stopPolling() {
    isPollingDesired = false
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    profileMetadataSyncTask?.cancel()
    profileMetadataSyncTask = nil
    pollingTask?.cancel()
    pollingTask = nil
    rssPollingTask?.cancel()
    rssPollingTask = nil
    noticeDismissTask?.cancel()
    noticeDismissTask = nil
    cancelPendingWidgetSnapshotWrites()
    stopBackgroundUpdateChecks()
    transferHistoryLoadTask?.cancel()
    transferHistoryLoadTask = nil
    diskSpaceCheckTask?.cancel()
    diskSpaceCheckTask = nil
    enqueueFleetControl { monitor in
      await monitor.stopAll()
    }
    diskSpaceCheckToken = nil
    cancelActivePushDispatchTasks()
    cancelInFlightPortTest()
    cancelInFlightInspectorDetailsRefresh()
  }

  func refreshNow() {
    pollingBackoff.reset()
    if currentBackoffDelay != nil {
      currentBackoffDelay = nil
    }
    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      pollingTask?.cancel()
      pollingTask = nil
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
      return
    }
    if !connectionState.isConnected {
      connectionState = .connecting
    }
    if isPollingDesired || pollingTask != nil {
      startPolling(initialManualRefresh: true)
      return
    }
    let epoch = connectionEpoch
    Task { [weak self] in
      guard let self else { return }
      await self.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
      guard epoch == self.connectionEpoch else { return }
      if self.selectedProfile.isLocalTransmission && !self.connectionState.isConnected {
        await self.checkLocalDaemonStatus()
      }
    }
  }

  private enum SyncFetchMode {
    case delta
    case full
  }

  private struct SyncBundle {
    let delta: TorrentDeltaResponse
    let stats: SessionStats
    let config: SessionConfig?
  }

  private struct AcceptedFullRefresh {
    let torrents: [Torrent]
    let stats: SessionStats
    let config: SessionConfig?
    let finalSessionState: BackendSessionSyncState
  }

  private enum AcceptedRefresh {
    case full(AcceptedFullRefresh)
    case delta(
      mergeResult: TorrentDeltaMergeResult,
      stats: SessionStats,
      config: SessionConfig?,
      finalSessionState: BackendSessionSyncState
    )
    case sparseDelta(
      plan: SparseTorrentDeltaPlan,
      stats: SessionStats,
      config: SessionConfig?,
      finalSessionState: BackendSessionSyncState
    )
  }

  /// Synchronously commits an accepted full refresh after final staleness checks.
  private func applyFullRefresh(_ accepted: AcceptedFullRefresh) -> Bool {
    let resolvedFullTorrents = applyingOptimisticOverlays(to: accepted.torrents)
    hasCompletedFullTorrentSync = true
    deltaTicksSinceFullSync = 0
    let torrentsChanged = (resolvedFullTorrents != torrents)
    if torrentsChanged {
      torrents = resolvedFullTorrents
    }
    return torrentsChanged
  }

  private nonisolated static func fetchSyncBundle(
    from client: any TorrentBackend,
    mode: SyncFetchMode,
    fetchSession: Bool
  ) async throws -> SyncBundle {
    if client.engineKind == .qbittorrent {
      let delta: TorrentDeltaResponse
      switch mode {
      case .delta:
        delta = try await client.getRecentlyActiveTorrents()
      case .full:
        delta = try await client.getTorrentDelta(target: .all)
      }
      let config = fetchSession ? try await client.getSession() : nil
      let stats: SessionStats
      if let bundledStats = delta.sessionStats {
        stats = bundledStats
      } else {
        stats = try await client.getSessionStats()
      }
      return SyncBundle(delta: delta, stats: stats, config: config)
    }

    let delta: TorrentDeltaResponse
    let stats: SessionStats
    let config: SessionConfig?
    switch mode {
    case .delta:
      async let fetchedDelta = client.getRecentlyActiveTorrents()
      async let fetchedStats = client.getSessionStats()
      config = fetchSession ? try await client.getSession() : nil
      (delta, stats) = try await (fetchedDelta, fetchedStats)
    case .full:
      async let fetchedTorrents = client.getTorrents()
      async let fetchedStats = client.getSessionStats()
      config = fetchSession ? try await client.getSession() : nil
      let (torrents, loadedStats) = try await (fetchedTorrents, fetchedStats)
      delta = TorrentDeltaResponse(torrents: torrents, removedIDs: [])
      stats = loadedStats
    }
    return SyncBundle(delta: delta, stats: stats, config: config)
  }

  private nonisolated static func fetchFullResyncBundle(
    from client: any TorrentBackend
  ) async throws -> (torrents: [Torrent], stats: SessionStats, config: SessionConfig) {
    let bundle = try await fetchSyncBundle(from: client, mode: .full, fetchSession: true)
    guard let config = bundle.config else {
      throw TransmissionRPCError.decodingError("Missing session configuration in full resync.")
    }
    return (bundle.delta.torrents, bundle.stats, config)
  }

  func refresh(
    forceSessionFetch: Bool = false,
    forceFullSync: Bool = false,
    isManual: Bool = false
  ) async {
    _ = await performRefresh(
      forceSessionFetch: forceSessionFetch, forceFullSync: forceFullSync, isManual: isManual
    )
  }

  /// Only a successful, unsuperseded refresh can authorize a destructive action.
  func performRefresh(
    forceSessionFetch: Bool, forceFullSync: Bool, isManual: Bool
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
      return false
    }
    if let failure = serverCredentialFailures[selectedProfileID] {
      connectionState = .disconnected(failure.redactedMessage)
      return false
    }
    let epoch = connectionEpoch
    lastRefreshStartedEpoch = epoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }

    refreshGeneration += 1
    let refreshGen = refreshGeneration
    let refreshProfileID = selectedProfile.id
    let activeEndpointAtStart = selectedProfile.activeEndpoint
    let pendingConfirmationIDAtStart = pendingEndpointConfirmations[refreshProfileID]?.id

    if forceFullSync {
      pendingForceFullSync = true
    }
    if forceSessionFetch {
      pendingForceSessionFetch = true
    }
    let effectiveForceSessionFetch = forceSessionFetch || pendingForceSessionFetch
    let sessionGenAtStart = sessionConfigGeneration

    if isManual {
      activeManualRefreshCount += 1
      if !isRefreshing {
        isRefreshing = true
      }
    }
    defer {
      if isManual {
        activeManualRefreshCount = max(0, activeManualRefreshCount - 1)
        if activeManualRefreshCount == 0 && isRefreshing {
          isRefreshing = false
        }
      }
    }

    await beforeRefreshSessionStateForTesting?()
    let sessionStateBefore = await client.sessionSyncState
    guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
      return false
    }

    let sessionRotatedBeforeFetch =
      hasCompletedFullTorrentSync
      && lastSyncedSessionState != nil
      && sessionStateBefore != lastSyncedSessionState
    let deltaAgeExceeded =
      hasCompletedFullTorrentSync && isDeltaSyncAgeExceeded(at: nowProvider())
    // A superseded refresh can finish during the session read. Check both flags together.
    let effectiveForceFullSync = forceFullSync || pendingForceFullSync
    let isQBitClient = client.engineKind == .qbittorrent
    let mustForceFullSync =
      effectiveForceFullSync
      || sessionRotatedBeforeFetch
      || deltaAgeExceeded
      || (isQBitClient && activeQBitSyncCount > 0)
    let mustForceSessionFetch =
      effectiveForceSessionFetch || sessionRotatedBeforeFetch || deltaAgeExceeded

    let shouldUseDelta =
      hasCompletedFullTorrentSync
      && !mustForceFullSync
      && connectionState.isConnected
      && deltaTicksSinceFullSync < Self.fullResyncIntervalTicks

    // qBittorrent can advance the RID before tracker and preference requests finish.
    var awaitingQBitCommit = isQBitClient
    if isQBitClient {
      activeQBitSyncCount += 1
    }
    defer {
      if awaitingQBitCommit && epoch == connectionEpoch {
        activeQBitSyncCount -= 1
        pendingForceFullSync = true
      }
    }

    let errorBox = NetworkErrorObservation.Box()
    do {
      // A heartbeat renews the safety badge, so verify the daemon's settings on that poll.
      let shouldFetchSession =
        mustForceSessionFetch || sessionConfig == nil || (pollTickCount % 8 == 0)
        || shouldVerifyWidgetSession(at: nowProvider())
      let acceptedRefresh: AcceptedRefresh

      if shouldUseDelta {
        let initialBundle = try await NetworkErrorObservation.$current.withValue(errorBox) {
          try await withBoundClient(for: epoch) { boundClient in
            try await Self.fetchSyncBundle(
              from: boundClient,
              mode: .delta,
              fetchSession: shouldFetchSession
            )
          }
        }
        let delta = initialBundle.delta
        let stats = initialBundle.stats
        let initialConfig = initialBundle.config
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }
        let sessionStateAfter = await client.sessionSyncState
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }

        let adjustedDeltaTorrents = applyingOptimisticOverlays(to: delta.torrents)
        let sessionRotatedDuringFetch = sessionStateAfter != sessionStateBefore
        let canAttemptInPlaceMerge =
          !sessionRotatedDuringFetch
          && !delta.hasUnresolvedIdentityChanges
          && delta.removedIDs.isEmpty
          && torrents.count == stats.torrentCount
          && torrentDeltaIdentityIndex?.matches(torrents) == true
        let sparsePlan: SparseTorrentDeltaPlan? =
          canAttemptInPlaceMerge
          ? TorrentDeltaMerger.planSparseInPlaceUpdate(
            current: torrents,
            updated: adjustedDeltaTorrents,
            removedIDs: delta.removedIDs,
            identityIndex: torrentDeltaIdentityIndex
          )
          : nil
        if let sparsePlan {
          acceptedRefresh = .sparseDelta(
            plan: sparsePlan,
            stats: stats,
            config: initialConfig,
            finalSessionState: sessionStateAfter
          )
        } else {
          let mergeResult = TorrentDeltaMerger.mergeWithDiff(
            current: torrents,
            updated: adjustedDeltaTorrents,
            removedIDs: delta.removedIDs,
            identityIndex: torrentDeltaIdentityIndex
          )
          let countMismatch = mergeResult.torrents.count != stats.torrentCount
          let needsFullResync =
            sessionRotatedDuringFetch
            || delta.hasUnresolvedIdentityChanges
            || mergeResult.hasIdentityMismatch
            || countMismatch

          if needsFullResync {
            let (fullTorrents, latestStats, latestConfig) =
              try await NetworkErrorObservation
              .$current.withValue(errorBox) {
                try await withBoundClient(for: epoch) { boundClient in
                  try await Self.fetchFullResyncBundle(from: boundClient)
                }
              }
            guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration
            else {
              return false
            }
            let postResyncSessionState = await client.sessionSyncState
            acceptedRefresh = .full(
              AcceptedFullRefresh(
                torrents: fullTorrents,
                stats: latestStats,
                config: latestConfig,
                finalSessionState: postResyncSessionState
              )
            )
          } else {
            acceptedRefresh = .delta(
              mergeResult: mergeResult,
              stats: stats,
              config: initialConfig,
              finalSessionState: sessionStateAfter
            )
          }
        }
      } else {
        let initialBundle = try await NetworkErrorObservation.$current.withValue(errorBox) {
          try await withBoundClient(for: epoch) { boundClient in
            try await Self.fetchSyncBundle(
              from: boundClient,
              mode: .full,
              fetchSession: shouldFetchSession
            )
          }
        }
        let fullTorrents = initialBundle.delta.torrents
        let stats = initialBundle.stats
        let initialConfig = initialBundle.config
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }
        let sessionStateAfter = await client.sessionSyncState
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }

        if sessionStateBefore.sessionID != nil && sessionStateAfter != sessionStateBefore {
          let (reloadedTorrents, reloadedStats, reloadedConfig) =
            try await NetworkErrorObservation
            .$current.withValue(errorBox) {
              try await withBoundClient(for: epoch) { boundClient in
                try await Self.fetchFullResyncBundle(from: boundClient)
              }
            }
          guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
            return false
          }
          let postResyncSessionState = await client.sessionSyncState
          acceptedRefresh = .full(
            AcceptedFullRefresh(
              torrents: reloadedTorrents,
              stats: reloadedStats,
              config: reloadedConfig,
              finalSessionState: postResyncSessionState
            )
          )
        } else {
          acceptedRefresh = .full(
            AcceptedFullRefresh(
              torrents: fullTorrents,
              stats: stats,
              config: initialConfig,
              finalSessionState: sessionStateAfter
            )
          )
        }
      }

      guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
        return false
      }

      let newStats: SessionStats
      let fetchedConfig: SessionConfig?
      let usedDelta: Bool
      let finalSessionState: BackendSessionSyncState
      let torrentsChanged: Bool
      let deltaChangedTorrents: [Torrent]
      let deltaRemovedIDs: [TorrentID]
      let fleetBrowserRevBeforeApply = fleetBrowserRevision
      let rowCountBeforeApply = torrents.count
      let hadUniqueIndexBeforeApply = torrentsByID.count == rowCountBeforeApply
      let idSetProvenUnchanged: Bool

      switch acceptedRefresh {
      case .full(let accepted):
        usedDelta = false
        newStats = accepted.stats
        fetchedConfig = accepted.config
        finalSessionState = accepted.finalSessionState
        deltaChangedTorrents = []
        deltaRemovedIDs = []
        torrentsChanged = applyFullRefresh(accepted)
        idSetProvenUnchanged = !torrentsChanged
      case .delta(let mergeResult, let stats, let initialConfig, let sessionStateAfter):
        usedDelta = true
        newStats = stats
        fetchedConfig = initialConfig
        finalSessionState = sessionStateAfter
        deltaTicksSinceFullSync += 1
        torrentsChanged = mergeResult.didChange
        deltaChangedTorrents = mergeResult.changedTorrents
        deltaRemovedIDs = mergeResult.actuallyRemovedIDs
        idSetProvenUnchanged =
          !torrentsChanged
          || (hadUniqueIndexBeforeApply
            && mergeResult.reboundIdentityIndex != nil
            && mergeResult.actuallyRemovedIDs.isEmpty)
        if torrentsChanged {
          applyDeltaTorrents(
            mergeResult.torrents,
            changedTorrents: deltaChangedTorrents,
            removedIDs: deltaRemovedIDs,
            reboundIdentityIndex: mergeResult.reboundIdentityIndex
          )
        }
      case .sparseDelta(let plan, let stats, let initialConfig, let sessionStateAfter):
        usedDelta = true
        newStats = stats
        fetchedConfig = initialConfig
        finalSessionState = sessionStateAfter
        deltaTicksSinceFullSync += 1
        if let mergeResult = applySparseInPlaceTorrentUpdate(plan: plan) {
          torrentsChanged = mergeResult.didChange
          deltaChangedTorrents = mergeResult.changedTorrents
          deltaRemovedIDs = mergeResult.actuallyRemovedIDs
          idSetProvenUnchanged = true
          if torrentsChanged {
            applyDeltaTorrents(
              mergeResult.torrents,
              changedTorrents: deltaChangedTorrents,
              removedIDs: deltaRemovedIDs,
              reboundIdentityIndex: mergeResult.reboundIdentityIndex
            )
          }
        } else {
          torrentsChanged = false
          deltaChangedTorrents = []
          deltaRemovedIDs = []
          idSetProvenUnchanged = true
          pendingForceFullSync = true
        }
      }

      if !usedDelta {
        pendingForceFullSync = false
      }
      if awaitingQBitCommit {
        activeQBitSyncCount -= 1
        awaitingQBitCommit = false
      }
      if fetchedConfig != nil {
        pendingForceSessionFetch = false
      }
      lastSyncedSessionState = finalSessionState
      pollingBackoff.recordSuccess()
      if currentBackoffDelay != nil {
        currentBackoffDelay = nil
      }
      let statsChanged = (sessionStats != newStats)
      if statsChanged {
        sessionStats = newStats
      }
      var configChanged = false
      if let fetchedConfig, sessionGenAtStart == sessionConfigGeneration {
        if sessionConfig != fetchedConfig {
          sessionConfig = fetchedConfig
          configChanged = true
        } else {
          lastWidgetSessionCheckAt = nowProvider()
        }
      }
      let wasDisconnected = !connectionState.isConnected
      if wasDisconnected {
        if lastRPCErrorCategory != .none {
          lastRPCErrorCategory = .none
        }
        connectionState = .connected
      }
      let now = nowProvider()
      lastSuccessfulSyncAt = now
      refreshTrackerFailureGroupsIfNeeded(now: now)
      let refreshWidgetImmediately = wasDisconnected || deltaAgeExceeded
      if torrentsChanged || statsChanged || configChanged || refreshWidgetImmediately {
        syncDockTile()
        publishWidgetSnapshotIfNeeded(forceImmediate: refreshWidgetImmediately)
      } else if (fetchedConfig != nil && sessionGenAtStart == sessionConfigGeneration
        && shouldPublishWidgetHeartbeat(at: now))
        || shouldFlushPendingWidgetSnapshot(at: now)
      {
        publishWidgetSnapshotIfNeeded(forceImmediate: false, markDirtyIfThrottled: false)
      }
      lastPollCompletedAt = now
      if torrentsChanged
        || statsChanged
        || wasDisconnected
        || lastUpdatedAt == nil
        || abs(now.timeIntervalSince(lastUpdatedAt ?? .distantPast)) >= 60
      {
        lastUpdatedAt = now
      }
      let quantizedMinute = Self.quantizedMinuteDate(now)
      if quantizedMinute != relativeDateReferenceMinute {
        relativeDateReferenceMinute = quantizedMinute
      }
      pollTickCount += 1
      let (lifecycleNotifications, pushEvents) = evaluateRefreshNotificationsAndPushEvents(
        usedDelta: usedDelta,
        torrentsChanged: torrentsChanged,
        deltaChangedTorrents: deltaChangedTorrents,
        deltaRemovedIDs: deltaRemovedIDs,
        now: now
      )
      let quotaNotifications = recordTransferHistoryAndQuotaAlerts(
        now: now,
        isManual: isManual,
        effectiveForceFullSync: effectiveForceFullSync,
        torrentsChanged: torrentsChanged,
        statsChanged: statsChanged
      )
      let allNotifications = lifecycleNotifications + quotaNotifications
      scheduleBackgroundRefreshProbes(now: now, epoch: epoch)

      guard !Task.isCancelled, epoch == connectionEpoch else { return false }

      if torrentsChanged {
        let existingSelected = selectedTorrentIDs.filter { torrentsByID[$0] != nil }
        if existingSelected != selectedTorrentIDs {
          selectedTorrentIDs = existingSelected
        }
        reconcileInspectedSelection()
        if let anchor = selectionAnchorID, torrentsByID[anchor] == nil {
          selectionAnchorID =
            filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
        }
        if let focus = selectionFocusID, torrentsByID[focus] == nil {
          selectionFocusID =
            filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
        }
        if let scrollTarget = keyboardScrollTargetID, torrentsByID[scrollTarget] == nil {
          setKeyboardScrollTarget(nil)
        }
        if !labelEditorTargetIDs.isEmpty {
          labelEditorTargetIDs = labelEditorTargetIDs.filter { torrentsByID[$0] != nil }
          if labelEditorTargetIDs.isEmpty {
            isLabelEditorPresented = false
          }
        }
        if !moveDataTargetIDs.isEmpty {
          moveDataTargetIDs = moveDataTargetIDs.filter { torrentsByID[$0] != nil }
          if moveDataTargetIDs.isEmpty {
            isMoveDataSheetPresented = false
          }
        }
        if !batchTrackerReplaceTargetIDs.isEmpty {
          batchTrackerReplaceTargetIDs = batchTrackerReplaceTargetIDs.filter {
            torrentsByID[$0] != nil
          }
          if batchTrackerReplaceTargetIDs.isEmpty {
            isBatchTrackerReplaceSheetPresented = false
          }
        }
        if let request = trackerEditorRequest, !isTrackerEditorRequestValid(request) {
          trackerEditorRequest = nil
        }
        if let request = pendingRemoval, !hasAllRemovalTargets(for: request) {
          pendingRemoval = nil
        }
        if let pendingPause = pendingPauseConfirmation {
          switch pendingPause {
          case .single(let id):
            if let torrent = torrentsByID[id], !torrent.status.isPaused {
              break
            }
            pendingPauseConfirmation = nil
          case .batch(let ids):
            let remainingIDs = ids.filter { id in
              guard let torrent = torrentsByID[id] else { return false }
              return !torrent.status.isPaused
            }
            if remainingIDs.isEmpty {
              pendingPauseConfirmation = nil
            } else if remainingIDs != ids {
              pendingPauseConfirmation = .batch(torrentIDs: remainingIDs)
            }
          case .all:
            if !torrents.contains(where: { !$0.status.isPaused }) {
              pendingPauseConfirmation = nil
            }
          }
        }
      }

      recordThroughputSample(at: now)
      lastSuccessfulRefreshAt = now
      let activeEndpoint = selectedProfile.activeEndpoint
      if let activeConfig = sessionConfig {
        let identityOutcome = await resolveServerIdentitySnapshot(
          profileID: refreshProfileID,
          activeEndpointID: activeEndpoint.id,
          engine: selectedProfile.engine,
          activeConfig: activeConfig,
          stats: newStats,
          epoch: epoch,
          refreshGen: refreshGen,
          fleetBrowserRevBeforeApply: fleetBrowserRevBeforeApply,
          rowCountBeforeApply: rowCountBeforeApply,
          idSetProvenUnchanged: idSetProvenUnchanged
        )
        if identityOutcome == .supersededProfileOrRefresh {
          return false
        }
        if let recordConfig = sessionConfig {
          let safetySummary =
            recordConfig.isPTSafe
            ? L10n.string("PT Safe")
            : L10n.format("Unsafe: %@", recordConfig.unsafeProtocols.joined(separator: ", "))
          let version =
            recordConfig.version.isEmpty ? L10n.string("Unknown") : recordConfig.version
          recordEndpointConnection(
            ServerEndpointConnectionRecord(
              endpointID: activeEndpoint.id,
              displayAddress: activeEndpoint.displayAddress,
              succeeded: true,
              timestamp: now,
              redactedMessage: L10n.format("Connected · %@ · %@", version, safetySummary),
              daemonVersion: recordConfig.version,
              isPTSafe: recordConfig.isPTSafe
            ),
            for: refreshProfileID
          )
        }
      }
      if let pendingConfirmationIDAtStart,
        !Task.isCancelled,
        epoch == connectionEpoch,
        refreshGen == refreshGeneration,
        selectedProfileID == refreshProfileID,
        selectedProfile.activeEndpoint.id == activeEndpointAtStart.id,
        selectedProfile.activeEndpoint.id == activeEndpoint.id,
        pendingEndpointConfirmations[refreshProfileID]?.id == pendingConfirmationIDAtStart
      {
        pendingEndpointConfirmations.removeValue(forKey: refreshProfileID)
      }
      let observedRotation = await client.sessionSyncState.rotationCount
      if !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration {
        noteActiveBackendSessionRotation(observedRotation, for: selectedProfileID)
      }

      if ptSafeModeEnabled, sessionConfig?.isPTSafe != true {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true)
      }
      consumePendingJumpTargetIfReady()
      consumePendingAskPurePTNavigationIfReady()

      if !Task.isCancelled,
        epoch == connectionEpoch,
        refreshGen == refreshGeneration,
        isInspectorPresented,
        selectedTorrentID != nil
      {
        let shouldSkipIdleInspectorRefresh =
          usedDelta
          && !torrentsChanged
          && canSkipIdleInspectorDetailsRefresh()
        if !shouldSkipIdleInspectorRefresh {
          await refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
        }
      }

      guard epoch == connectionEpoch else { return false }
      if !allNotifications.isEmpty {
        await deliverNotifications(allNotifications)
      }
      if !pushEvents.isEmpty {
        enqueuePushEvents(pushEvents)
      }
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      await flushPendingAutoAddTorrentsIfNeeded(allowFallbackEnforcement: false)
      return !Task.isCancelled && epoch == connectionEpoch && refreshGen == refreshGeneration
    } catch {
      if Self.isCancellationError(error) {
        return false
      }
      if let rpcError = error as? TransmissionRPCError, rpcError == .profileChanged {
        return false
      }
      guard epoch == connectionEpoch, refreshGen == refreshGeneration else { return false }
      pendingJumpTarget = nil
      pendingAskPurePTNavigation = nil
      hasCompletedFullTorrentSync = false
      deltaTicksSinceFullSync = 0
      lastSuccessfulSyncAt = nil
      lastSyncedSessionState = nil
      pollingBackoff.recordFailure()
      currentBackoffDelay = pollingBackoff.nextDelay(baseInterval: pollingInterval)
      cancelInFlightInspectorDetailsRefresh()
      clearInspectorDetailCaches()
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let message = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      let failureKind = EndpointFailureClassification.classify(
        error: error,
        observedURLErrorCode: errorBox.lastURLErrorCode
      )
      let failedEndpoint = selectedProfile.activeEndpoint
      recordEndpointConnection(
        ServerEndpointConnectionRecord(
          endpointID: failedEndpoint.id,
          displayAddress: failedEndpoint.displayAddress,
          succeeded: false,
          timestamp: nowProvider(),
          redactedMessage: message,
          failureKind: failureKind
        ),
        for: selectedProfile.id
      )
      recordRPCError(error)
      if failureKind == .transportFailure,
        !restoreSafetyHold.isProfileHeld(selectedProfile.id),
        selectedProfile.hasApprovedAlternativeEndpoints,
        pendingEndpointConfirmations[selectedProfile.id] == nil
      {
        let failoverResult = await runActiveServerFailover(
          from: selectedProfile,
          currentEndpoint: failedEndpoint,
          epoch: epoch,
          refreshGen: refreshGen
        )
        switch failoverResult {
        case .switched, .needsConfirmation, .stopped, .cancelled:
          return false
        case .notSwitched, .alreadyProbing:
          break
        }
      }
      guard epoch == connectionEpoch, refreshGen == refreshGeneration else { return false }
      connectionState = .disconnected(message)
      syncDockTile()
      sessionConfig = nil
      sessionStats = nil
      resetPortReachability()
      publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: message)
      let disconnectPayload = notificationTracker.recordDisconnected(
        profileName: selectedProfile.name,
        address: failedEndpoint.displayAddress,
        errorMessage: message,
        settings: notificationSettings
      )
      let disconnectPushEvent = pushEventTracker.recordDisconnected(
        serverID: selectedProfile.id,
        profileName: selectedProfile.name,
        address: failedEndpoint.displayAddress,
        errorMessage: message,
        settings: pushNotificationSettings,
        now: nowProvider()
      )
      if selectedProfile.isLocalTransmission {
        await checkLocalDaemonStatus()
      }
      guard epoch == connectionEpoch else { return false }
      if let disconnectPayload {
        await deliverNotifications([disconnectPayload])
      }
      if let disconnectPushEvent {
        enqueuePushEvents([disconnectPushEvent])
      }
      return false
    }
  }

  func refreshSelectedTorrentPeers() async {
    await refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
  }

  private func evaluateRefreshNotificationsAndPushEvents(
    usedDelta: Bool,
    torrentsChanged: Bool,
    deltaChangedTorrents: [Torrent],
    deltaRemovedIDs: [TorrentID],
    now: Date
  ) -> ([AppNotificationPayload], [PushNotificationEvent]) {
    notificationTracker.recordConnected()
    let hasPushTarget = pushNotificationSettings.hasActiveDeliveryTarget
    if hasPushTarget {
      pushEventTracker.recordConnected()
    }
    let lifecycleNotifications: [AppNotificationPayload]
    var pushEvents: [PushNotificationEvent] = []
    if usedDelta {
      lifecycleNotifications = notificationTracker.processTorrentDelta(
        updated: deltaChangedTorrents,
        removedIDs: deltaRemovedIDs,
        profileName: selectedProfile.name,
        settings: notificationSettings
      )
      if hasPushTarget {
        pushEvents = pushEventTracker.processTorrentDelta(
          updated: deltaChangedTorrents,
          removedIDs: deltaRemovedIDs,
          serverID: selectedProfile.id,
          profileName: selectedProfile.name,
          hitAndRunPolicy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles,
          settings: pushNotificationSettings,
          now: now
        )
      }
    } else if !notificationTracker.hasBaseline || torrentsChanged {
      lifecycleNotifications = notificationTracker.processTorrentSnapshot(
        torrents,
        profileName: selectedProfile.name,
        settings: notificationSettings
      )
      if hasPushTarget {
        pushEvents = pushEventTracker.processTorrentSnapshot(
          torrents,
          serverID: selectedProfile.id,
          profileName: selectedProfile.name,
          hitAndRunPolicy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles,
          settings: pushNotificationSettings,
          now: now
        )
      }
    } else {
      lifecycleNotifications = []
      if hasPushTarget {
        if !pushEventTracker.hasBaseline {
          pushEvents = pushEventTracker.processTorrentSnapshot(
            torrents,
            serverID: selectedProfile.id,
            profileName: selectedProfile.name,
            hitAndRunPolicy: hitAndRunPolicy,
            trackerProfiles: trackerProfiles,
            settings: pushNotificationSettings,
            now: now
          )
        } else {
          pushEvents = pushEventTracker.evaluatePendingPersistentTrackerErrors(
            serverID: selectedProfile.id,
            profileName: selectedProfile.name,
            settings: pushNotificationSettings,
            now: now
          )
        }
      }
    }
    return (lifecycleNotifications, pushEvents)
  }

  private func recordTransferHistoryAndQuotaAlerts(
    now: Date,
    isManual: Bool,
    effectiveForceFullSync: Bool,
    torrentsChanged: Bool,
    statsChanged: Bool
  ) -> [AppNotificationPayload] {
    let currentHourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start
    let currentTotalUploaded = max(0, sessionStats?.cumulativeStats.uploadedBytes ?? 0)
    let currentTotalDownloaded = max(0, sessionStats?.cumulativeStats.downloadedBytes ?? 0)
    let byteDeltaThreshold = Self.transferHistoryByteDeltaThreshold
    let hasSignificantByteDelta: Bool
    if let prevUp = lastTransferHistoryTotalUploaded,
      let prevDown = lastTransferHistoryTotalDownloaded
    {
      let upDelta =
        currentTotalUploaded >= prevUp ? (currentTotalUploaded - prevUp) : currentTotalUploaded
      let downDelta =
        currentTotalDownloaded >= prevDown
        ? (currentTotalDownloaded - prevDown)
        : currentTotalDownloaded
      hasSignificantByteDelta = upDelta >= byteDeltaThreshold || downDelta >= byteDeltaThreshold
    } else {
      hasSignificantByteDelta = false
    }
    let shouldRecordHistory: Bool =
      if let lastRecorded = lastTransferHistoryRecordedAt {
        isManual
          || effectiveForceFullSync
          || abs(now.timeIntervalSince(lastRecorded)) >= Self.transferHistoryRecordInterval
          || currentHourStart != lastTransferHistoryHourStart
          || (hasSignificantByteDelta
            && abs(now.timeIntervalSince(lastRecorded))
              >= Self.transferHistoryMinByteDeltaInterval)
      } else {
        true
      }
    let hasQuotaRelevantChange = torrentsChanged || statsChanged
    let quotaCooldownElapsed =
      lastQuotaAlertsRecomputedAt.map {
        abs(now.timeIntervalSince($0)) >= Self.quotaAlertMinRecomputeInterval
      } ?? true
    let shouldRecomputeQuota: Bool
    if trackerQuotaAlertPolicy.isEnabled {
      if isManual || effectiveForceFullSync || quotaAlertsNeedsRecompute {
        shouldRecomputeQuota = true
      } else if hasQuotaRelevantChange || quotaAlertsDeferredByCooldown {
        if quotaCooldownElapsed {
          shouldRecomputeQuota = true
        } else {
          quotaAlertsDeferredByCooldown = true
          shouldRecomputeQuota = false
        }
      } else {
        shouldRecomputeQuota = false
      }
    } else {
      clearDisabledQuotaAlertsState()
      shouldRecomputeQuota = false
    }

    let analyticsSnapshot: SeedingAnalyticsSnapshot? =
      (shouldRecordHistory || shouldRecomputeQuota) ? seedingAnalytics : nil

    if shouldRecordHistory, let analyticsSnapshot {
      let updatedHistory = transferHistoryStore.record(
        analytics: analyticsSnapshot,
        for: selectedProfileID,
        at: now
      )
      if updatedHistory != transferHistory {
        transferHistory = updatedHistory
      }
      lastTransferHistoryRecordedAt = now
      lastTransferHistoryHourStart = currentHourStart
      lastTransferHistoryTotalUploaded = currentTotalUploaded
      lastTransferHistoryTotalDownloaded = currentTotalDownloaded
    }

    if shouldRecomputeQuota, let analyticsSnapshot {
      quotaAlertsDeferredByCooldown = false
      lastQuotaAlertsRecomputedAt = now
      return recomputeQuotaAlerts(
        snapshot: analyticsSnapshot,
        deliverNotifications: true
      )
    }
    return []
  }

  private func scheduleBackgroundRefreshProbes(now: Date, epoch: Int) {
    if let config = sessionConfig,
      portReachability == .unknown
        || lastTestedPeerPort != config.peerPort
        || (pushNotificationSettings.hasActiveDeliveryTarget
          && pushNotificationSettings.triggers.notifyOnPortUnreachable
          && lastPortTestedAt.map { now.timeIntervalSince($0) >= 900 } ?? false),
      portTestTask == nil
    {
      schedulePortReachabilityCheck()
    }

    if pushNotificationSettings.hasActiveDeliveryTarget,
      pushNotificationSettings.triggers.notifyOnLowDiskSpace,
      let dir = sessionConfig?.downloadDir,
      !dir.isEmpty,
      diskSpaceCheckTask == nil,
      lastDiskSpaceAlertCheckAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true
    {
      lastDiskSpaceAlertCheckAt = now
      let serverID = selectedProfile.id
      let profileName = selectedProfile.name
      let settingsSnapshot = pushNotificationSettings
      let checkToken = UUID()
      diskSpaceCheckToken = checkToken
      diskSpaceCheckTask = Task { @MainActor [weak self] in
        guard let self else { return }
        defer {
          if self.diskSpaceCheckToken == checkToken {
            self.diskSpaceCheckTask = nil
            self.diskSpaceCheckToken = nil
          }
        }
        do {
          guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
          guard await self.syncClientProfileIfNeeded(for: epoch) else { return }
          let freeSpace = try await self.withBoundClient(for: epoch) { rpcClient in
            try await rpcClient.getFreeSpace(path: dir)
          }
          guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
          if let diskEvent = self.pushEventTracker.recordDiskFreeSpace(
            freeSpace,
            serverID: serverID,
            profileName: profileName,
            settings: settingsSnapshot,
            now: now
          ) {
            self.enqueuePushEvents([diskEvent])
          }
        } catch {
          guard !Task.isCancelled else { return }
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          Self.logger.debug("Low disk space check failed: \(redacted, privacy: .public)")
        }
      }
    }
  }

  func refreshSelectedTorrentInspectorDetails(
    forcePiecesFetch: Bool = false,
    forceFileStatsFetch: Bool = false
  ) async {
    inspectorDetailsTask?.cancel()
    inspectorDetailsTask = nil
    inspectorDetailsGeneration += 1
    let generation = inspectorDetailsGeneration
    await performSelectedTorrentInspectorDetailsRefresh(
      forcePiecesFetch: forcePiecesFetch,
      forceFileStatsFetch: forceFileStatsFetch,
      generation: generation
    )
  }

  func scheduleSelectedTorrentInspectorDetailsRefresh() {
    inspectorDetailsTask?.cancel()
    inspectorDetailsGeneration += 1
    let generation = inspectorDetailsGeneration
    guard isInspectorPresented, selectedTorrentID != nil else {
      inspectorDetailsTask = nil
      return
    }
    inspectorDetailsTask = Task { [weak self] in
      guard let self, !Task.isCancelled, generation == self.inspectorDetailsGeneration else {
        return
      }
      guard self.isInspectorPresented, self.selectedTorrentID != nil else { return }
      await self.performSelectedTorrentInspectorDetailsRefresh(
        forcePiecesFetch: false,
        forceFileStatsFetch: false,
        generation: generation
      )
    }
  }

  func cancelInFlightInspectorDetailsRefresh() {
    inspectorDetailsTask?.cancel()
    inspectorDetailsTask = nil
    inspectorDetailsGeneration += 1
    isLoadingSelectedTorrentFiles = false
    isLoadingSelectedTorrentPieceMap = false
  }

  static let inspectorFilePathRefreshInterval: TimeInterval = 30

  private func needsPeriodicInspectorFilePathsRefresh(now: Date) -> Bool {
    guard let lastRefreshed = selectedTorrentFilesLastRefreshedAt else {
      return true
    }
    let elapsed = now.timeIntervalSince(lastRefreshed)
    return elapsed < 0 || elapsed >= Self.inspectorFilePathRefreshInterval
  }

  private func canSkipIdleInspectorDetailsRefresh() -> Bool {
    guard let torrentID = selectedTorrentID,
      let currentTorrent = torrentsByID[torrentID]
    else {
      return false
    }
    let identityKey = currentTorrent.stableIdentityKey
    let hasCachedStaticFiles =
      selectedTorrentFilesID == torrentID
      && selectedTorrentFilesIdentityKey == identityKey
      && !selectedTorrentFiles.isEmpty
    let needsPathRefresh = needsPeriodicInspectorFilePathsRefresh(now: nowProvider())
    let hasSyncedFileStats =
      hasCachedStaticFiles && selectedTorrentFileStats.count == selectedTorrentFiles.count
    let isPausedWithNoPeers =
      currentTorrent.status.isPaused
      && currentTorrent.peersConnected == 0
      && selectedTorrentPeersIdentityKey == identityKey
      && selectedTorrentPeers.isEmpty
    let hasCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == identityKey
    return hasCachedStaticFiles && !needsPathRefresh && hasSyncedFileStats && isPausedWithNoPeers
      && hasCachedPieceMap
  }

  private func performSelectedTorrentInspectorDetailsRefresh(
    forcePiecesFetch: Bool,
    forceFileStatsFetch: Bool,
    generation: Int
  ) async {
    guard !Task.isCancelled,
      generation == inspectorDetailsGeneration,
      let torrentID = selectedTorrentID,
      connectionState.isConnected
    else {
      return
    }
    let epoch = connectionEpoch
    let currentTorrent = torrentsByID[torrentID]
    let expectedIdentityKey = currentTorrent?.stableIdentityKey
    let hasCachedStaticFiles =
      selectedTorrentFilesID == torrentID
      && selectedTorrentFilesIdentityKey == expectedIdentityKey
      && !selectedTorrentFiles.isEmpty
    let needsPeriodicPathRefresh = needsPeriodicInspectorFilePathsRefresh(now: nowProvider())
    let shouldFetchStaticFiles = !hasCachedStaticFiles || needsPeriodicPathRefresh
    let hasSyncedFileStats =
      hasCachedStaticFiles && selectedTorrentFileStats.count == selectedTorrentFiles.count
    let isTorrentStableForFileStats =
      currentTorrent?.status.isPaused == true
      || (currentTorrent?.isCompleted == true && currentTorrent?.status != .check)
    let shouldFetchFileStats =
      forceFileStatsFetch || !hasSyncedFileStats || !isTorrentStableForFileStats
    let shouldFetchPeers =
      !(currentTorrent?.status.isPaused == true
      && (currentTorrent?.peersConnected ?? 0) == 0
      && selectedTorrentPeersIdentityKey == expectedIdentityKey
      && selectedTorrentPeers.isEmpty)
    let hasCompleteCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == expectedIdentityKey
      && selectedTorrentPieceMap?.isComplete == true
      && (currentTorrent?.isCompleted == true)
      && currentTorrent?.status != .check
    let hasPausedCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == expectedIdentityKey
      && currentTorrent?.status.isPaused == true
    let shouldFetchPieces =
      forcePiecesFetch || (!hasCompleteCachedPieceMap && !hasPausedCachedPieceMap)

    if selectedTorrentFilesID != torrentID || selectedTorrentFilesIdentityKey != expectedIdentityKey
    {
      isLoadingSelectedTorrentFiles = true
    }
    if shouldFetchPieces,
      selectedTorrentPieceMap?.torrentID != torrentID
        || selectedTorrentPieceMapIdentityKey != expectedIdentityKey
    {
      isLoadingSelectedTorrentPieceMap = true
    }

    defer {
      if epoch == connectionEpoch,
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      {
        if isLoadingSelectedTorrentFiles {
          isLoadingSelectedTorrentFiles = false
        }
        if isLoadingSelectedTorrentPieceMap {
          isLoadingSelectedTorrentPieceMap = false
        }
        inspectorDetailsTask = nil
      }
    }

    do {
      guard await syncClientProfileIfNeeded(for: epoch),
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      else {
        return
      }
      let detailed = try await withBoundClient(for: epoch) { client in
        try await client.getTorrents(
          ids: [torrentID],
          includeFiles: shouldFetchStaticFiles,
          includeFileStats: shouldFetchFileStats,
          includePeers: shouldFetchPeers,
          includePieces: shouldFetchPieces
        )
      }
      guard !Task.isCancelled,
        epoch == connectionEpoch,
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      else {
        return
      }
      guard let fetched = detailed.first else { return }
      let fetchedIdentityKey = fetched.stableIdentityKey
      if let expectedIdentityKey, fetchedIdentityKey != expectedIdentityKey {
        clearInspectorDetailCaches()
        return
      }
      if let liveTorrent = torrentsByID[torrentID],
        liveTorrent.stableIdentityKey != fetchedIdentityKey
      {
        clearInspectorDetailCaches()
        return
      }
      let hasReturnedStaticFiles = shouldFetchStaticFiles || !fetched.files.isEmpty
      if hasReturnedStaticFiles && selectedTorrentFiles != fetched.files {
        selectedTorrentFiles = fetched.files
      }
      if hasReturnedStaticFiles {
        selectedTorrentFilesLastRefreshedAt = nowProvider()
      }
      if shouldFetchFileStats {
        let adjustedFileStats = applyingOptimisticFileOverrides(
          to: fetched.fileStats,
          torrentID: torrentID
        )
        if selectedTorrentFileStats != adjustedFileStats {
          selectedTorrentFileStats = adjustedFileStats
        }
      }
      if selectedTorrentFilesID != torrentID {
        selectedTorrentFilesID = torrentID
      }
      if selectedTorrentFilesIdentityKey != fetchedIdentityKey {
        selectedTorrentFilesIdentityKey = fetchedIdentityKey
      }
      if shouldFetchPeers {
        if selectedTorrentPeers != fetched.peers {
          selectedTorrentPeers = fetched.peers
        }
        if selectedTorrentPeersIdentityKey != fetchedIdentityKey {
          selectedTorrentPeersIdentityKey = fetchedIdentityKey
        }
      }
      if shouldFetchPieces, let pieceMap = fetched.pieceMap {
        if selectedTorrentPieceMap != pieceMap {
          selectedTorrentPieceMap = pieceMap
        }
        if selectedTorrentPieceMapIdentityKey != fetchedIdentityKey {
          selectedTorrentPieceMapIdentityKey = fetchedIdentityKey
        }
      }
    } catch {
      // Inspector detail refresh is supplementary; keep existing snapshot on transient hiccup.
    }
  }

  private enum IdentitySnapshotUpdateOutcome {
    case updated
    case discardedSample
    case supersededProfileOrRefresh
  }

  private var serverIdentitySampleCache: ServerIdentitySampleCache {
    ServerIdentitySampleRegistry.cache(for: self)
  }

  internal var identitySampleRebuildCountForTesting: Int {
    serverIdentitySampleCache.rebuildCountForTesting
  }

  internal var identitySampleReuseCountForTesting: Int {
    serverIdentitySampleCache.reuseCountForTesting
  }

  internal var identitySampleStaleDiscardCountForTesting: Int {
    serverIdentitySampleCache.staleDiscardCountForTesting
  }

  internal var identitySampleLastBuildWasOnMainThreadForTesting: Bool? {
    serverIdentitySampleCache.lastBuildWasOnMainThreadForTesting
  }

  internal var identitySampleBuildHookForTesting: (@Sendable () async -> Void)? {
    get { serverIdentitySampleCache.buildHookForTesting }
    set { serverIdentitySampleCache.buildHookForTesting = newValue }
  }

  private func resolveServerIdentitySnapshot(
    profileID: UUID,
    activeEndpointID: UUID,
    engine: EngineKind,
    activeConfig: SessionConfig,
    stats: SessionStats,
    epoch: Int,
    refreshGen: UInt64,
    fleetBrowserRevBeforeApply: UInt64,
    rowCountBeforeApply: Int,
    idSetProvenUnchanged: Bool
  ) async -> IdentitySnapshotUpdateOutcome {
    let sampleCache = serverIdentitySampleCache
    let configRevision = endpointConfigRevisionByProfileID[profileID, default: 0]
    let fleetBrowserRevAfterApply = fleetBrowserRevision
    let rowCountAfterApply = torrents.count

    if idSetProvenUnchanged,
      let cached = sampleCache.entry,
      cached.profileID == profileID,
      cached.endpointID == activeEndpointID,
      cached.engine == engine,
      cached.configRevision == configRevision,
      cached.epoch == epoch,
      cached.fleetBrowserRevision == fleetBrowserRevBeforeApply,
      cached.rowCount == rowCountBeforeApply,
      rowCountAfterApply == rowCountBeforeApply,
      let existingIdentity = serverIdentitiesByProfileID[profileID],
      existingIdentity.engine == engine,
      existingIdentity.sampleInfoHashes == cached.sampleInfoHashes
    {
      sampleCache.reuseCountForTesting += 1
      sampleCache.entry = CachedServerIdentitySample(
        profileID: profileID,
        endpointID: activeEndpointID,
        engine: engine,
        configRevision: configRevision,
        epoch: epoch,
        fleetBrowserRevision: fleetBrowserRevAfterApply,
        rowCount: rowCountAfterApply,
        sampleInfoHashes: cached.sampleInfoHashes
      )
      let updatedIdentity = ServerIdentitySnapshot(
        engine: engine,
        daemonVersion: activeConfig.version,
        downloadDir: activeConfig.downloadDir,
        torrentCount: max(stats.torrentCount, rowCountAfterApply),
        sampleInfoHashes: cached.sampleInfoHashes
      )
      if existingIdentity != updatedIdentity {
        serverIdentitiesByProfileID[profileID] = updatedIdentity
      }
      return .updated
    }

    if rowCountAfterApply == 0 {
      sampleCache.latestBuildToken &+= 1
      let emptyHashes: Set<String> = []
      sampleCache.entry = CachedServerIdentitySample(
        profileID: profileID,
        endpointID: activeEndpointID,
        engine: engine,
        configRevision: configRevision,
        epoch: epoch,
        fleetBrowserRevision: fleetBrowserRevAfterApply,
        rowCount: 0,
        sampleInfoHashes: emptyHashes
      )
      serverIdentitiesByProfileID[profileID] = ServerIdentitySnapshot(
        engine: engine,
        daemonVersion: activeConfig.version,
        downloadDir: activeConfig.downloadDir,
        torrentCount: stats.torrentCount,
        sampleInfoHashes: emptyHashes
      )
      return .updated
    }

    sampleCache.latestBuildToken &+= 1
    let buildToken = sampleCache.latestBuildToken
    sampleCache.rebuildCountForTesting += 1
    let torrentsSnapshot = torrents
    let buildHook = sampleCache.buildHookForTesting
    let computed = await Self.computeServerIdentitySampleOffMainActor(
      torrents: torrentsSnapshot,
      hook: buildHook
    )
    if sampleCache.latestBuildToken == buildToken {
      sampleCache.lastBuildWasOnMainThreadForTesting = computed.wasOnMainThread
    }

    guard !Task.isCancelled,
      epoch == connectionEpoch,
      refreshGen == refreshGeneration,
      selectedProfileID == profileID,
      selectedProfile.activeEndpoint.id == activeEndpointID,
      selectedProfile.engine == engine,
      endpointConfigRevisionByProfileID[profileID, default: 0] == configRevision,
      let liveConfig = sessionConfig
    else {
      sampleCache.staleDiscardCountForTesting += 1
      return .supersededProfileOrRefresh
    }

    guard let sampledHashes = computed.sampleInfoHashes,
      sampleCache.latestBuildToken == buildToken,
      fleetBrowserRevision == fleetBrowserRevAfterApply,
      torrents.count == rowCountAfterApply
    else {
      sampleCache.staleDiscardCountForTesting += 1
      return .discardedSample
    }

    sampleCache.entry = CachedServerIdentitySample(
      profileID: profileID,
      endpointID: activeEndpointID,
      engine: engine,
      configRevision: configRevision,
      epoch: epoch,
      fleetBrowserRevision: fleetBrowserRevAfterApply,
      rowCount: rowCountAfterApply,
      sampleInfoHashes: sampledHashes
    )
    serverIdentitiesByProfileID[profileID] = ServerIdentitySnapshot(
      engine: engine,
      daemonVersion: liveConfig.version,
      downloadDir: liveConfig.downloadDir,
      torrentCount: max(stats.torrentCount, rowCountAfterApply),
      sampleInfoHashes: sampledHashes
    )
    return .updated
  }

  private nonisolated static func computeServerIdentitySampleOffMainActor(
    torrents: [Torrent],
    hook: (@Sendable () async -> Void)?
  ) async -> (sampleInfoHashes: Set<String>?, wasOnMainThread: Bool) {
    let worker = Task.detached(priority: .utility) { () -> (Set<String>?, Bool) in
      let isMain = Self.isRunningOnMainThread()
      if let hook {
        await hook()
      }
      if Task.isCancelled {
        return (nil, isMain)
      }
      let sampled = ServerIdentitySnapshot.sampleCanonicalInfoHashes(
        from: torrents.lazy.map(\.id)
      )
      if Task.isCancelled {
        return (nil, isMain)
      }
      return (sampled, isMain)
    }
    return await withTaskCancellationHandler {
      await worker.value
    } onCancel: {
      worker.cancel()
    }
  }

  private nonisolated static func isRunningOnMainThread() -> Bool {
    Thread.isMainThread
  }

}

private struct CachedServerIdentitySample {
  let profileID: UUID
  let endpointID: UUID
  let engine: EngineKind
  let configRevision: UInt64
  let epoch: Int
  let fleetBrowserRevision: UInt64
  let rowCount: Int
  let sampleInfoHashes: Set<String>
}

@MainActor
private final class ServerIdentitySampleCache {
  var entry: CachedServerIdentitySample?
  var latestBuildToken: UInt64 = 0
  var rebuildCountForTesting: Int = 0
  var reuseCountForTesting: Int = 0
  var staleDiscardCountForTesting: Int = 0
  var lastBuildWasOnMainThreadForTesting: Bool?
  var buildHookForTesting: (@Sendable () async -> Void)?
}

@MainActor
private enum ServerIdentitySampleRegistry {
  private static let caches =
    NSMapTable<AppState, ServerIdentitySampleCache>.weakToStrongObjects()

  static func cache(for appState: AppState) -> ServerIdentitySampleCache {
    if let existing = caches.object(forKey: appState) {
      return existing
    }
    let created = ServerIdentitySampleCache()
    caches.setObject(created, forKey: appState)
    return created
  }
}
