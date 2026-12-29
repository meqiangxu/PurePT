import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Torrent Actions

  func toggleStartPause(for torrent: Torrent, bypassHitAndRunConfirmation: Bool = false) async {
    if torrent.status.isPaused {
      await startTorrents([torrent])
    } else {
      await pauseTorrents([torrent], bypassHitAndRunConfirmation: bypassHitAndRunConfirmation)
    }
  }

  func toggleStartPauseSelected() async {
    let targets = selectedTorrents
    guard !targets.isEmpty else { return }
    if targets.count == 1, let single = targets.first {
      await toggleStartPause(for: single)
      return
    }
    let allPaused = targets.allSatisfy { $0.status.isPaused }
    if allPaused {
      await startTorrents(targets)
    } else {
      await pauseTorrents(targets)
    }
  }

  private enum OptimisticStartStopMode {
    case start
    case pause
  }

  private func applyOptimisticStartStopOverlays(
    for targets: [Torrent],
    mode: OptimisticStartStopMode
  ) -> [TorrentID: Torrent] {
    var snapshotsByID: [TorrentID: Torrent] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    snapshotsByID.reserveCapacity(targets.count)
    optimisticByID.reserveCapacity(targets.count)

    for target in targets {
      let current = torrentsByID[target.id] ?? target
      snapshotsByID[current.id] = current
      var overlay = activeOptimisticTorrentOverlays[current.id] ?? OptimisticTorrentOverlay()
      switch mode {
      case .start:
        let nextStatus: TorrentStatus = current.isCompleted ? .seed : .download
        overlay.status = nextStatus
        overlay.rateDownload = nil
        overlay.rateUpload = nil
        overlay.eta = nil
        activeOptimisticTorrentOverlays[current.id] = overlay
        optimisticByID[current.id] = current.updatingOptimisticFields(status: nextStatus)
      case .pause:
        overlay.status = .stopped
        overlay.rateDownload = 0
        overlay.rateUpload = 0
        overlay.eta = -1
        activeOptimisticTorrentOverlays[current.id] = overlay
        optimisticByID[current.id] = current.updatingOptimisticFields(
          status: .stopped,
          rateDownload: 0,
          rateUpload: 0,
          eta: -1
        )
      }
    }
    applyOptimisticTorrentUpdates(optimisticByID)
    return snapshotsByID
  }

  private func executeOptimisticStartStop(
    epoch: Int,
    targets: [Torrent],
    ids: [TorrentID],
    keys: [InFlightActionKey],
    mode: OptimisticStartStopMode,
    rpcAction: () async throws -> Void,
    onSuccessNotice: () -> (message: String, style: ActionNotice.Style),
    errorNoticePrefix: (String) -> String
  ) async {
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    if mode == .start && ptSafeModeEnabled {
      let isSafe = await verifyOrEnforcePTSafeModeForActiveTransfer(epoch: epoch)
      guard epoch == connectionEpoch else { return }
      if !isSafe {
        clearStartStopOptimisticState(for: ids, keys: keys)
        showNotice(blockedResumeNoticeMessage(), style: .warning)
        return
      }
    }

    let snapshotsByID = applyOptimisticStartStopOverlays(for: targets, mode: mode)

    do {
      try await rpcAction()
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearStartStopOptimisticState(for: ids, keys: keys)
      let notice = onSuccessNotice()
      showNotice(notice.message, style: notice.style)
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearStartStopOptimisticState(for: ids, keys: keys)
      rollbackStatusFields(from: snapshotsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(errorNoticePrefix(redacted), style: .error)
    }
  }

  func startTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !inFlightActionKeys.contains(.startStopAll) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let pausedTargets = uniqueTargets.filter { $0.status.isPaused }
    let effectiveTargets = pausedTargets.isEmpty ? uniqueTargets : pausedTargets
    let eligibleTargets = effectiveTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: ids,
      keys: keys,
      mode: .start,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.startTorrents(ids: ids)
        }
      },
      onSuccessNotice: {
        if eligibleTargets.count == 1, let first = eligibleTargets.first {
          return (L10n.format("Resumed %@", first.name), .info)
        }
        return (L10n.format("Resumed %lld torrents", eligibleTargets.count), .info)
      },
      errorNoticePrefix: { L10n.format("Action failed: %@", $0) }
    )
  }

  var needsLinkedTrackerDetails: Bool {
    selectedProfile.engine == .qbittorrent && hitAndRunPolicy.isEnabled
      && (trackerProfiles.contains { $0.linkedHitAndRunOverrideID != nil }
        || (trackerProfilesUnreadable && hasActiveTrackerOverrides))
  }

  /// Merge full qBittorrent tracker lists into live rows so confirmations and the
  /// reclaimer use the same protection as the action that opened them.
  func verifiedTrackerTargets(_ targets: [Torrent], epoch: Int) async -> [Torrent]? {
    guard epoch == connectionEpoch, !Task.isCancelled else { return nil }
    guard needsLinkedTrackerDetails, !targets.isEmpty else { return targets }
    guard await syncClientProfileIfNeeded(for: epoch) else { return nil }
    do {
      let details = try await withBoundClient(for: epoch) { backend in
        try await DaemonSafetyOperations.loadTargetsWithTrackers(
          targets, using: backend, includePaused: true
        )
      }
      guard epoch == connectionEpoch, !Task.isCancelled else { return nil }
      var updates: [TorrentID: Torrent] = [:]
      for detail in details {
        guard let live = torrentsByID[detail.id] else {
          showNotice(L10n.string("Torrent is no longer available."), style: .warning)
          return nil
        }
        let confirmed = live.isPrivateUnknown && !detail.isPrivateUnknown
        let trackerTelemetryChanged =
          !live.hasTrackerStatsTelemetry && detail.hasTrackerStatsTelemetry
        if live.trackerStats != detail.trackerStats || confirmed || trackerTelemetryChanged {
          updates[detail.id] = live.mergingVerifiedTrackerDetails(from: detail)
        }
      }
      if !updates.isEmpty {
        torrents = torrents.map { updates[$0.id] ?? $0 }
      }
      return targets.compactMap { torrentsByID[$0.id] }
    } catch {
      if epoch == connectionEpoch && !Self.isCancellationOrProfileChange(error) {
        showNotice(L10n.string("Could not verify all trackers."), style: .error)
      }
      return nil
    }
  }

  func pauseTorrents(
    _ targets: [Torrent],
    bypassHitAndRunConfirmation: Bool = false
  ) async {
    let epoch = connectionEpoch
    let active = deduplicatedTorrents(targets).filter { !$0.status.isPaused }
    guard canVerifyTrackerProtection(for: active),
      let verified = await verifiedTrackerTargets(active, epoch: epoch),
      canVerifyTrackerProtection(for: verified)
    else { return }
    let runningTargets = verified.filter { !$0.status.isPaused }
    guard !runningTargets.isEmpty else { return }
    let protectedRunning = runningTargets.filter { hitAndRunEvaluation(for: $0).isProtected }
    if !protectedRunning.isEmpty,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      if runningTargets.count == 1, let single = runningTargets.first {
        presentPauseConfirmation(.single(torrentID: single.id))
      } else {
        presentPauseConfirmation(.batch(torrentIDs: runningTargets.map(\.id)))
      }
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let eligibleTargets = runningTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !inFlightActionKeys.contains(.startStopAll), !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: ids,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: ids)
        }
      },
      onSuccessNotice: {
        if eligibleTargets.count == 1, let first = eligibleTargets.first {
          let evaluation = self.hitAndRunEvaluation(for: first)
          if evaluation.isProtected {
            return (
              L10n.format(
                "Paused %@ · H&R needs %@",
                first.name,
                evaluation.shortRemainingSummary
              ),
              .warning
            )
          }
          return (L10n.format("Paused %@", first.name), .info)
        }
        if !protectedRunning.isEmpty {
          let key =
            protectedRunning.count == 1
            ? "Paused %lld torrents · %lld H&R-protected torrent below target"
            : "Paused %lld torrents · %lld H&R-protected torrents below target"
          return (L10n.format(key, eligibleTargets.count, protectedRunning.count), .warning)
        }
        return (L10n.format("Paused %lld torrents", eligibleTargets.count), .info)
      },
      errorNoticePrefix: { L10n.format("Action failed: %@", $0) }
    )
  }

  func startAllTorrents() async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !hasActiveStartStopAction else { return }
    let pausedTargets = torrents.filter { $0.status.isPaused }
    let ids = pausedTargets.map(\.id)
    let keys = [InFlightActionKey.startStopAll] + ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: pausedTargets,
      ids: ids,
      keys: keys,
      mode: .start,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.startTorrents(ids: nil)
        }
      },
      onSuccessNotice: { (L10n.string("Resumed all torrents"), .success) },
      errorNoticePrefix: { L10n.format("Failed to resume all: %@", $0) }
    )
  }

  func pauseAllTorrents(bypassHitAndRunConfirmation: Bool = false) async {
    let epoch = connectionEpoch
    let active = torrents.filter { !$0.status.isPaused }
    guard canVerifyTrackerProtection(for: active) else { return }
    if needsLinkedTrackerDetails {
      guard let verified = await verifiedTrackerTargets(active, epoch: epoch),
        canVerifyTrackerProtection(for: verified),
        Set(verified.map(\.id)) == Set(torrents.filter { !$0.status.isPaused }.map(\.id))
      else { return }
    }
    let protectedRunningCount = torrents.reduce(0) { partial, torrent in
      guard !torrent.status.isPaused else { return partial }
      return partial + (hitAndRunEvaluation(for: torrent).isProtected ? 1 : 0)
    }

    if protectedRunningCount > 0,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      presentPauseConfirmation(.all)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !hasActiveStartStopAction else { return }
    let runningTargets = torrents.filter { !$0.status.isPaused }
    let ids = runningTargets.map(\.id)
    let keys = [InFlightActionKey.startStopAll] + ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: runningTargets,
      ids: ids,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: nil)
        }
      },
      onSuccessNotice: {
        if protectedRunningCount > 0 {
          let key =
            protectedRunningCount == 1
            ? "Paused all torrents · %lld H&R-protected torrent below target"
            : "Paused all torrents · %lld H&R-protected torrents below target"
          return (L10n.format(key, protectedRunningCount), .warning)
        }
        return (L10n.string("Paused all torrents"), .info)
      },
      errorNoticePrefix: { L10n.format("Failed to pause all: %@", $0) }
    )
  }

  func pauseNonProtectedTorrents(from targets: [Torrent]? = nil) async {
    let epoch = connectionEpoch
    let pool: [Torrent]
    if let targets {
      var seenIDs = Set<TorrentID>()
      pool = targets.compactMap { target in
        guard seenIDs.insert(target.id).inserted else { return nil }
        return torrentsByID[target.id]
      }
    } else {
      pool = torrents
    }
    let active = pool.filter { !$0.status.isPaused }
    guard canVerifyTrackerProtection(for: active),
      let verified = await verifiedTrackerTargets(active, epoch: epoch),
      canVerifyTrackerProtection(for: verified)
    else { return }
    let nonProtectedTargets = verified.filter {
      !$0.status.isPaused && !hitAndRunEvaluation(for: $0).isProtected
    }

    guard !nonProtectedTargets.isEmpty else {
      showNotice(L10n.string("All active torrents are H&R protected"), style: .info)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let eligibleTargets = nonProtectedTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !inFlightActionKeys.contains(.startStopAll), !eligibleTargets.isEmpty else { return }
    let nonProtectedIDs = eligibleTargets.map(\.id)
    let keys = nonProtectedIDs.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: nonProtectedIDs,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: nonProtectedIDs)
        }
      },
      onSuccessNotice: {
        let key =
          nonProtectedIDs.count == 1
          ? "Paused %lld non-H&R torrent"
          : "Paused %lld non-H&R torrents"
        return (L10n.format(key, nonProtectedIDs.count), .success)
      },
      errorNoticePrefix: { L10n.format("Failed to pause torrents: %@", $0) }
    )
  }

  func matchesOriginatingContext(
    expectedProfileID: UUID?,
    expectedEpoch: Int?,
    epoch: Int
  ) -> Bool {
    guard connectionState.isConnected, epoch == connectionEpoch else { return false }
    if let expectedProfileID, expectedProfileID != selectedProfileID {
      return false
    }
    if let expectedEpoch, expectedEpoch != epoch {
      return false
    }
    return true
  }

  func updateTorrentSeedingLimits(
    for torrent: Torrent,
    update: TorrentSeedingLimitsUpdate,
    expectedProfileID: UUID? = nil,
    expectedEpoch: Int? = nil
  ) async {
    let epoch = connectionEpoch
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      ),
      torrentsByID[torrent.id] != nil
    else { return }
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      ),
      torrentsByID[torrent.id] != nil
    else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentSeedingLimits(ids: [torrent.id], update: update)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if let refreshed = torrentsByID[torrent.id] {
        let eval = hitAndRunEvaluation(for: refreshed)
        if let conflict = eval.daemonLimitConflictWarning(for: refreshed, session: sessionConfig) {
          showNotice(L10n.format("Limits updated · Warning: %@", conflict), style: .warning)
          return
        }
      }
      showNotice(L10n.format("Updated seeding limits for %@", torrent.name), style: .success)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update seeding limits: %@", redacted),
        style: .error
      )
    }
  }

  // MARK: - Global Bandwidth & Turtle Mode

  func applyExternalSessionConfig(_ config: SessionConfig) {
    sessionConfigGeneration += 1
    sessionConfig = config
    publishWidgetSnapshotIfNeeded(forceImmediate: true)
    if ptSafeModeEnabled && !config.isPTSafe && !isOnboardingPresented {
      Task { [weak self] in
        await self?.enforcePTSafeModeIfNeeded(announceIfChanged: true, requireConnected: false)
      }
    }
  }

  func toggleTurtleMode() async {
    await setTurtleModeEnabled(!isTurtleModeEnabled)
  }

  func setTurtleModeEnabled(_ enabled: Bool) async {
    guard connectionState.isConnected else { return }
    if enabled, let config = sessionConfig,
      config.altSpeedDown < 1 || config.altSpeedUp < 1
    {
      showNotice(
        L10n.string(
          "Set Turtle Mode download and upload caps to at least 1 KB/s before enabling."
        ),
        style: .error
      )
      return
    }
    let update = SessionUpdate(altSpeedEnabled: enabled)
    let message: String
    if enabled, let config = sessionConfig {
      let down = Formatters.speedLimitKBps(config.altSpeedDown)
      let up = Formatters.speedLimitKBps(config.altSpeedUp)
      message = L10n.format("Turtle Mode enabled (↓ %@ · ↑ %@)", down, up)
    } else if enabled {
      message = L10n.string("Turtle Mode enabled")
    } else {
      message = L10n.string("Turtle Mode disabled")
    }
    _ = await updateGlobalBandwidth(update, successMessage: message)
  }

  @discardableResult
  func updateGlobalBandwidth(_ update: SessionUpdate, successMessage: String? = nil) async -> Bool {
    guard connectionState.isConnected else { return false }

    // Preserve PT Safe Mode invariant: global bandwidth updates never alter DHT/PEX/LPD flags.
    var sanitized = update
    sanitized.dhtEnabled = nil
    sanitized.pexEnabled = nil
    sanitized.lpdEnabled = nil

    do {
      try TransmissionRPCClient.validateSessionUpdate(sanitized)
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(L10n.format("Could not update bandwidth limits: %@", detail), style: .error)
      return false
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch), connectionState.isConnected else {
      return false
    }
    isUpdatingGlobalBandwidth = true
    defer {
      if epoch == connectionEpoch {
        isUpdatingGlobalBandwidth = false
      }
    }

    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration

    do {
      let sessionUpdate = sanitized
      try await withBoundClient(for: epoch) { client in
        try await client.setSession(sessionUpdate)
      }
      guard epoch == connectionEpoch else { return false }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      showNotice(
        successMessage ?? L10n.string("Updated global bandwidth limits"),
        style: .success
      )
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update bandwidth limits: %@", detail), style: .error)
      return false
    }
  }

  @discardableResult
  func updateDaemonSettings(_ update: SessionUpdate, successMessage: String? = nil) async -> Bool {
    guard connectionState.isConnected else { return false }

    // Preserve PT Safe Mode invariant: daemon panel updates never alter DHT/PEX/LPD flags.
    var sanitized = update
    sanitized.dhtEnabled = nil
    sanitized.pexEnabled = nil
    sanitized.lpdEnabled = nil

    do {
      try TransmissionRPCClient.validateSessionUpdate(sanitized)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Failed to update daemon settings: %@", detail), style: .error)
      return false
    }

    if let downloadDir = sanitized.downloadDir {
      sanitized.downloadDir = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let incompleteDir = sanitized.incompleteDir {
      sanitized.incompleteDir = incompleteDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch), connectionState.isConnected else {
      return false
    }
    let previousPeerPort = sessionConfig?.peerPort
    let previousPortForwarding = sessionConfig?.portForwardingEnabled
    isUpdatingDaemonSettings = true
    defer {
      if epoch == connectionEpoch {
        isUpdatingDaemonSettings = false
      }
    }

    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration

    do {
      let sessionUpdate = sanitized
      try await withBoundClient(for: epoch) { client in
        try await client.setSession(sessionUpdate)
      }
      guard epoch == connectionEpoch else { return false }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }

      if verified.peerPort != previousPeerPort
        || verified.portForwardingEnabled != previousPortForwarding
      {
        resetPortReachability()
        schedulePortReachabilityCheck()
      }

      showNotice(
        successMessage ?? L10n.string("Saved daemon & network settings"),
        style: .success
      )

      if ptSafeModeEnabled && !verified.isPTSafe {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true, requireConnected: false)
      }

      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Failed to update daemon settings: %@", detail), style: .error)
      return false
    }
  }

}
