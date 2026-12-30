import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Move Data, Per-Torrent Bandwidth & Queue Controls

  func moveTorrents(_ targets: [Torrent], to location: String, move: Bool) async throws {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("No torrents selected to move."))
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Destination path cannot be empty."))
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    guard !move && !client.capabilities.supportsLocationChangeWithoutMove else {
      let targetProfile = selectedProfile
      let digest = BatchOperationDigest.forMove(location: trimmed, moveFiles: move)
      let intentItems = uniqueTargets.map { torrent in
        BatchOperationItem(
          torrentID: torrent.id,
          torrentIdentityKey: torrent.stableIdentityKey,
          status: .requested,
          evidenceDigest: digest,
          updatedAt: nowProvider()
        )
      }
      guard
        let batchRecord = recordBatchIntent(
          profile: targetProfile,
          kind: .moveData,
          items: intentItems
        )
      else {
        throw BatchOperationLogError.writeFailed(
          batchHistoryLastError ?? L10n.string("Could not record operation intent.")
        )
      }
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setLocation(ids: uniqueTargets.map(\.id), location: trimmed, move: move)
        }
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
        updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
      )
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1

      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        let key = move ? "Moved %@ to %@" : "Updated location for %@ to %@"
        showNotice(L10n.format(key, first.name, trimmed), style: .success)
      } else {
        let key = move ? "Moved %lld torrents to %@" : "Updated location for %lld torrents to %@"
        showNotice(L10n.format(key, uniqueTargets.count, trimmed), style: .success)
      }
      await refresh(forceSessionFetch: false)
      return
    }
    throw TransmissionRPCError.invalidArgument(
      L10n.string(
        "qBittorrent always moves files on disk when changing location and does not support "
          + "metadata-only relinking."
      )
    )
  }

  func updateTorrentBandwidth(
    for targets: [Torrent],
    update: TorrentBandwidthUpdate,
    successMessage: String? = nil,
    expectedProfileID: UUID? = nil,
    expectedEpoch: Int? = nil
  ) async {
    let epoch = connectionEpoch
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      )
    else { return }
    let capabilities = backendCapabilities
    let effectiveUpdate = TorrentBandwidthUpdate(
      downloadLimited: update.downloadLimited,
      downloadLimit: update.downloadLimit,
      uploadLimited: update.uploadLimited,
      uploadLimit: update.uploadLimit,
      honorsSessionLimits: capabilities.supportsHonorsSessionLimits
        ? update.honorsSessionLimits : nil,
      bandwidthPriority: capabilities.supportsTorrentBandwidthPriority
        ? update.bandwidthPriority : nil
    )
    let uniqueTargets = deduplicatedTorrents(targets).filter { torrentsByID[$0.id] != nil }
    guard !uniqueTargets.isEmpty, effectiveUpdate.hasAnyUpdate else { return }
    do {
      try TransmissionRPCClient.validateTorrentBandwidthUpdate(effectiveUpdate)
    } catch {
      recordRPCError(error)
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(L10n.format("Could not update torrent bandwidth: %@", detail), style: .error)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      )
    else { return }
    let eligibleTargets = uniqueTargets.filter {
      torrentsByID[$0.id] != nil && !inFlightActionKeys.contains(.bandwidth($0.id))
    }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.bandwidth($0) }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    var snapshotsByID: [TorrentID: Torrent] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    for target in eligibleTargets {
      let current = torrentsByID[target.id] ?? target
      snapshotsByID[current.id] = current
      var overlay = activeOptimisticTorrentOverlays[current.id] ?? OptimisticTorrentOverlay()
      overlay.bandwidthUpdate = effectiveUpdate
      activeOptimisticTorrentOverlays[current.id] = overlay
      optimisticByID[current.id] = overlay.applying(to: current)
    }
    applyOptimisticTorrentUpdates(optimisticByID)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentBandwidth(ids: ids, update: effectiveUpdate)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearBandwidthOptimisticState(for: ids, keys: keys)
      if let successMessage {
        showNotice(successMessage, style: .success)
      } else if eligibleTargets.count == 1, let first = eligibleTargets.first {
        showNotice(L10n.format("Updated bandwidth settings for %@", first.name), style: .success)
      } else {
        showNotice(
          L10n.format("Updated bandwidth settings for %lld torrents", eligibleTargets.count),
          style: .success
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearBandwidthOptimisticState(for: ids, keys: keys)
      rollbackBandwidthFields(from: snapshotsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update torrent bandwidth: %@", detail), style: .error)
    }
  }

  func setBandwidthPriority(
    _ priority: TorrentBandwidthPriority,
    for targets: [Torrent]
  ) async {
    guard backendCapabilities.supportsTorrentBandwidthPriority else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let message: String
    if uniqueTargets.count == 1, let first = uniqueTargets.first {
      message = L10n.format("Set priority to %@ for %@", priority.label, first.name)
    } else {
      message = L10n.format(
        "Set priority to %@ for %lld torrents",
        priority.label,
        uniqueTargets.count
      )
    }
    await updateTorrentBandwidth(
      for: uniqueTargets,
      update: TorrentBandwidthUpdate(bandwidthPriority: priority),
      successMessage: message
    )
  }

  func moveTorrentsInQueue(_ targets: [Torrent], action: TorrentQueueAction) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !inFlightActionKeys.contains(.queueAll) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let eligibleTargets = uniqueTargets.filter { !inFlightActionKeys.contains(.queue($0.id)) }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)

    let targetIDSet = Set(ids)
    let newPositions = TorrentQueueOrderPlanner.reorderedQueuePositions(
      torrents: torrents,
      targetIDs: targetIDSet,
      action: action
    )
    var oldPositionsByID: [TorrentID: Int] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    for torrent in torrents {
      guard let nextPos = newPositions[torrent.id], nextPos != torrent.queuePosition else {
        continue
      }
      oldPositionsByID[torrent.id] = torrent.queuePosition
      var overlay = activeOptimisticTorrentOverlays[torrent.id] ?? OptimisticTorrentOverlay()
      overlay.queuePosition = nextPos
      activeOptimisticTorrentOverlays[torrent.id] = overlay
      optimisticByID[torrent.id] = torrent.updatingOptimisticFields(queuePosition: nextPos)
    }
    let affectedIDs = Array(oldPositionsByID.keys)
    let lockedIDs = Array(Set(affectedIDs + ids))
    let keys = [InFlightActionKey.queueAll] + lockedIDs.map { InFlightActionKey.queue($0) }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()
    applyOptimisticTorrentUpdates(optimisticByID)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.moveTorrentQueue(ids: ids, action: action)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearQueueOptimisticState(for: affectedIDs, keys: keys)
      if eligibleTargets.count == 1, let first = eligibleTargets.first {
        showNotice(L10n.format("Moved %@ %@", first.name, action.noticePhrase), style: .info)
      } else {
        showNotice(
          L10n.format("Moved %lld torrents %@", eligibleTargets.count, action.noticePhrase),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearQueueOptimisticState(for: affectedIDs, keys: keys)
      rollbackQueuePositions(oldPositionsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update queue order: %@", detail), style: .error)
    }
  }

  func verifyTorrent(_ torrent: Torrent) async {
    await verifyTorrents([torrent])
  }

  func verifyTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.verifyTorrents(ids: uniqueTargets.map(\.id))
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        showNotice(L10n.format("Verifying local data for %@", first.name), style: .info)
      } else {
        showNotice(
          L10n.format("Verifying local data for %lld torrents", uniqueTargets.count),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(L10n.format("Verify failed: %@", redacted), style: .error)
    }
  }

  func reannounceTorrent(_ torrent: Torrent) async {
    await reannounceTorrents([torrent])
  }

  func reannounceTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.reannounceTorrents(ids: uniqueTargets.map(\.id))
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        showNotice(L10n.format("Reannounced %@ to tracker", first.name), style: .info)
      } else {
        showNotice(
          L10n.format("Reannounced %lld torrents to trackers", uniqueTargets.count),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(L10n.format("Reannounce failed: %@", redacted), style: .error)
    }
  }

  func withSerializedLabelMutation(
    epoch: Int,
    body: () async -> Void
  ) async {
    _ = await withSerializedLabelMutation(epoch: epoch, defaultResult: ()) {
      await body()
    }
  }

  func withSerializedLabelMutation<T: Sendable>(
    epoch: Int,
    defaultResult: T,
    body: () async -> T
  ) async -> T {
    if isLabelMutationInFlight {
      await withCheckedContinuation { continuation in
        labelMutationWaiters.append(continuation)
      }
    } else {
      isLabelMutationInFlight = true
    }
    defer {
      if !labelMutationWaiters.isEmpty {
        let next = labelMutationWaiters.removeFirst()
        next.resume()
      } else {
        isLabelMutationInFlight = false
      }
    }
    guard epoch == connectionEpoch else { return defaultResult }
    guard await syncClientProfileIfNeeded(for: epoch) else { return defaultResult }
    return await body()
  }

  func addLabels(_ rawLabels: [String], to targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let normalized = TorrentLabelUtility.normalizeList(rawLabels)
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !normalized.isEmpty, !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performAddLabels(normalized, toIDs: targetIDs, epoch: epoch)
    }
  }

  private func performAddLabels(
    _ normalized: [String],
    toIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }

    let updates = groupedLabelUpdates(for: liveTargets) { torrent in
      TorrentLabelUtility.merging(existing: torrent.labels, adding: normalized)
    }
    guard !updates.isEmpty else {
      showNotice(L10n.string("Selected torrents already have those labels"), style: .info)
      return
    }

    let labelSummary = normalized.joined(separator: ", ")
    let successMessage =
      liveTargets.count == 1
      ? L10n.format("Added label %@ to %@", labelSummary, liveTargets[0].name)
      : L10n.format("Added label %@ to %lld torrents", labelSummary, liveTargets.count)
    await applyGroupedLabelUpdates(updates, successMessage: successMessage, epoch: epoch)
  }

  func removeLabel(_ label: String, from targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label) else { return }
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performRemoveLabel(normalized, fromIDs: targetIDs, epoch: epoch)
    }
  }

  private func performRemoveLabel(
    _ normalized: String,
    fromIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }

    let updates = groupedLabelUpdates(for: liveTargets) { torrent in
      TorrentLabelUtility.removing(normalized, from: torrent.labels)
    }
    guard !updates.isEmpty else { return }

    let successMessage =
      liveTargets.count == 1
      ? L10n.format("Removed label %@ from %@", normalized, liveTargets[0].name)
      : L10n.format("Removed label %@ from %lld torrents", normalized, liveTargets.count)
    await applyGroupedLabelUpdates(updates, successMessage: successMessage, epoch: epoch)
  }

  func toggleLabel(_ label: String, for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label) else { return }
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
      guard !liveTargets.isEmpty else { return }
      if labelMembership(normalized, in: liveTargets) == .all {
        await performRemoveLabel(normalized, fromIDs: liveTargets.map(\.id), epoch: epoch)
      } else {
        await performAddLabels([normalized], toIDs: liveTargets.map(\.id), epoch: epoch)
      }
    }
  }

  func setLabels(_ rawLabels: [String], for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let normalized = TorrentLabelUtility.normalizeList(rawLabels)
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performSetLabels(normalized, forIDs: targetIDs, epoch: epoch)
    }
  }

  private func performSetLabels(
    _ normalized: [String],
    forIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }
    let ids = liveTargets.map(\.id)
    let intentItems = liveTargets.map { torrent in
      let delta = BatchLabelDelta.makeSafe(prior: torrent.labels, target: normalized)
      return BatchOperationItem(
        torrentID: torrent.id,
        torrentIdentityKey: torrent.stableIdentityKey,
        status: .requested,
        labelDelta: delta,
        updatedAt: nowProvider()
      )
    }
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .labelChange,
        items: intentItems
      )
    else {
      return
    }

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentLabels(ids: ids, labels: normalized)
      }
      updateBatchItems(
        recordID: batchRecord.id,
        updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
      )
      guard epoch == connectionEpoch else { return }
      applyCommittedLabelsOptimistically(normalized, toIDs: ids)
      refreshGeneration += 1
      if normalized.isEmpty {
        if liveTargets.count == 1 {
          showNotice(L10n.format("Cleared labels on %@", liveTargets[0].name), style: .info)
        } else {
          showNotice(
            L10n.format("Cleared labels on %lld torrents", liveTargets.count),
            style: .info
          )
        }
      } else if liveTargets.count == 1 {
        showNotice(L10n.format("Updated labels for %@", liveTargets[0].name), style: .success)
      } else {
        showNotice(
          L10n.format("Updated labels for %lld torrents", liveTargets.count),
          style: .success
        )
      }
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false)
      }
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
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update labels: %@", redacted),
        style: .error
      )
    }
  }

  func clearLabels(for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let targetIDs = deduplicatedTorrents(targets).filter { !$0.labels.isEmpty }.map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      let liveWithLabels = targetIDs.compactMap { torrentsByID[$0] }.filter { !$0.labels.isEmpty }
      guard !liveWithLabels.isEmpty else { return }
      await performSetLabels([], forIDs: liveWithLabels.map(\.id), epoch: epoch)
    }
  }

  func requestRemoveTorrent(_ torrent: Torrent) {
    requestRemoveTorrents([torrent])
  }

  func requestRemoveTorrents(_ targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    guard canVerifyTrackerProtection(for: uniqueTargets) else { return }
    if needsLinkedTrackerDetails {
      let epoch = connectionEpoch
      Task {
        guard let verified = await verifiedTrackerTargets(uniqueTargets, epoch: epoch),
          canVerifyTrackerProtection(for: verified)
        else {
          return
        }
        requestVerifiedRemoval(verified)
      }
      return
    }
    requestVerifiedRemoval(uniqueTargets)
  }

  private func requestVerifiedRemoval(_ uniqueTargets: [Torrent]) {
    let requiresWarning = uniqueTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    if confirmBeforeDelete || requiresWarning {
      let request = PendingRemovalRequest(torrentIDs: uniqueTargets.map(\.id))
      if !isMainWindowOpen {
        pendingMainWindowSheet = .removal(request)
        requestMainWindowFocus()
        return
      }
      guard !isAnyModalSheetPresented || pendingRemoval != nil else { return }
      pendingRemoval = request
      requestMainWindowFocus()
    } else {
      Task { await removeTorrents(uniqueTargets, deleteLocalData: false) }
    }
  }

  func presentPauseConfirmation(_ confirmation: PendingPauseConfirmation) {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .pauseConfirmation(confirmation)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || pendingPauseConfirmation != nil else { return }
    pendingPauseConfirmation = confirmation
    requestMainWindowFocus()
  }

  func removeTorrent(_ torrent: Torrent, deleteLocalData: Bool) async {
    await removeTorrents([torrent], deleteLocalData: deleteLocalData)
  }

  func removeTorrents(
    _ targets: [Torrent],
    deleteLocalData: Bool,
    verifiedKey: RemovalSafetyKey? = nil
  ) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard canVerifyTrackerProtection(for: targets) else { return }
    // File-list probes only cover known IDs. Another client may have added a
    // cross-seed since the last poll, so require a full inventory before deletion.
    if let verifiedKey, deleteLocalData {
      guard verifiedKey == removalSafetyKey(for: verifiedKey.request),
        targets.map(\.id) == verifiedKey.request.torrentIDs,
        await performRefresh(forceSessionFetch: false, forceFullSync: true, isManual: false),
        verifiedKey == removalSafetyKey(for: verifiedKey.request)
      else {
        showNotice(
          L10n.string("Cross-Seed Verification Incomplete — Local Deletion Disabled"),
          style: .warning
        )
        return
      }
      guard canVerifyTrackerProtection(for: liveTorrents(for: verifiedKey.request)) else { return }
    }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    var checkedTargets: [Torrent] = []
    if needsLinkedTrackerDetails {
      let warned = Set(
        uniqueTargets.filter {
          hitAndRunPolicy.evaluate(for: $0, trackerProfiles: trackerProfiles).requiresRemovalWarning
        }.map(\.id))
      guard let verified = await verifiedTrackerTargets(uniqueTargets, epoch: epoch),
        canVerifyTrackerProtection(for: verified)
      else { return }
      if verified.contains(where: {
        hitAndRunEvaluation(for: $0).requiresRemovalWarning
          && (verifiedKey == nil || !warned.contains($0.id))
      }) {
        requestVerifiedRemoval(verified)
        return
      }
      if let verifiedKey, verifiedKey != removalSafetyKey(for: verifiedKey.request) { return }
      checkedTargets = verified
    }
    // Activity and cleanup criteria can change without changing the file safety key.
    // Revalidate after the daemon refresh and before sending either kind of removal.
    if let verifiedKey, let requestEpoch = verifiedKey.request.reclaimConnectionEpoch {
      guard requestEpoch == connectionEpoch,
        targets.map(\.id) == verifiedKey.request.torrentIDs
      else {
        showNotice(L10n.string("Torrent is no longer available."), style: .warning)
        return
      }
      guard canVerifyTrackerProtection(for: liveTorrents(for: verifiedKey.request)) else { return }
      guard await canConfirmReclaimRemoval(verifiedKey.request) else {
        if canVerifyTrackerProtection(for: liveTorrents(for: verifiedKey.request)) {
          showNotice(L10n.string("Torrent is no longer available."), style: .warning)
        }
        return
      }
      guard
        // An older library scan can finish during revalidation. Never authorize removal
        // from a report that replaced the action's freshly fetched tracker information.
        checkedTargets.allSatisfy({ checked in
          guard let live = torrentsByID[checked.id] else { return false }
          return live.trackerStats == checked.trackerStats
            && live.isPrivate == checked.isPrivate
            && live.isPrivateUnknown == checked.isPrivateUnknown
        }),
        verifiedKey == removalSafetyKey(for: verifiedKey.request)
      else {
        showNotice(L10n.string("Torrent is no longer available."), style: .warning)
        return
      }
    }
    let ids = uniqueTargets.map(\.id)
    let idSet = Set(ids)
    let intentItems = uniqueTargets.map { torrent in
      BatchOperationItem(
        torrentID: torrent.id,
        torrentIdentityKey: torrent.stableIdentityKey,
        status: .requested,
        wasLocalDataDeletionRequested: deleteLocalData,
        updatedAt: nowProvider()
      )
    }
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .removal,
        items: intentItems
      )
    else {
      return
    }

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.removeTorrents(ids: ids, deleteLocalData: deleteLocalData)
      }
      updateBatchItems(
        recordID: batchRecord.id,
        updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
      )
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      torrents.removeAll { idSet.contains($0.id) }
      notificationTracker.removeTorrents(uniqueTargets)
      pushEventTracker.removeTorrents(uniqueTargets)
      selectedTorrentIDs.subtract(idSet)
      if let anchor = selectionAnchorID, idSet.contains(anchor) {
        selectionAnchorID =
          filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
      }
      if let focus = selectionFocusID, idSet.contains(focus) {
        selectionFocusID =
          filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
      }
      if let scrollTarget = keyboardScrollTargetID, idSet.contains(scrollTarget) {
        setKeyboardScrollTarget(nil)
      }
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        let key = deleteLocalData ? "Removed %@ and local files" : "Removed %@"
        showNotice(L10n.format(key, first.name), style: .info)
      } else {
        let key =
          deleteLocalData ? "Removed %lld torrents and local files" : "Removed %lld torrents"
        showNotice(L10n.format(key, uniqueTargets.count), style: .info)
      }
      await refresh(forceSessionFetch: false)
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
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to remove torrent: %@", redacted),
        style: .error
      )
    }
  }

  func setFileWanted(torrentID: TorrentID, fileIndex: Int, wanted: Bool) async {
    await setFilesWanted(torrentID: torrentID, fileIndices: [fileIndex], wanted: wanted)
  }

  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueIndices = Array(Set(fileIndices.filter { $0 >= 0 })).sorted()
    let eligibleIndices = uniqueIndices.filter {
      !inFlightActionKeys.contains(.fileWanted(torrentID: torrentID, fileIndex: $0))
    }
    guard !eligibleIndices.isEmpty else { return }
    let keys = eligibleIndices.map {
      InFlightActionKey.fileWanted(torrentID: torrentID, fileIndex: $0)
    }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    let previousWantedByIndex = snapshotFileWanted(torrentID: torrentID, indices: eligibleIndices)
    var overlayMap = activeOptimisticFileWanted[torrentID] ?? [:]
    for index in eligibleIndices {
      overlayMap[index] = wanted
    }
    activeOptimisticFileWanted[torrentID] = overlayMap
    applyOptimisticFileStats(
      torrentID: torrentID,
      wantedUpdates: Dictionary(uniqueKeysWithValues: eligibleIndices.map { ($0, wanted) }),
      priorityUpdates: [:]
    )

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setFilesWanted(
          torrentID: torrentID,
          fileIndices: eligibleIndices,
          wanted: wanted
        )
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearFileWantedOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if selectedTorrentID == torrentID,
        isInspectorPresented || hasMatchingCachedFileStats(for: torrentID)
      {
        await refreshSelectedTorrentInspectorDetails(
          forcePiecesFetch: false,
          forceFileStatsFetch: true
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      clearFileWantedOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      applyOptimisticFileStats(
        torrentID: torrentID,
        wantedUpdates: previousWantedByIndex,
        priorityUpdates: [:]
      )
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update file selection: %@", redacted),
        style: .error
      )
    }
  }

  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueIndices = Array(Set(fileIndices.filter { $0 >= 0 })).sorted()
    let eligibleIndices = uniqueIndices.filter {
      !inFlightActionKeys.contains(.filePriority(torrentID: torrentID, fileIndex: $0))
    }
    guard !eligibleIndices.isEmpty else { return }
    let keys = eligibleIndices.map {
      InFlightActionKey.filePriority(torrentID: torrentID, fileIndex: $0)
    }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    let previousPriorityByIndex = snapshotFilePriority(
      torrentID: torrentID,
      indices: eligibleIndices
    )
    var overlayMap = activeOptimisticFilePriority[torrentID] ?? [:]
    for index in eligibleIndices {
      overlayMap[index] = priority.rawValue
    }
    activeOptimisticFilePriority[torrentID] = overlayMap
    applyOptimisticFileStats(
      torrentID: torrentID,
      wantedUpdates: [:],
      priorityUpdates: Dictionary(
        uniqueKeysWithValues: eligibleIndices.map { ($0, priority.rawValue) }
      )
    )

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setFilesPriority(
          torrentID: torrentID,
          fileIndices: eligibleIndices,
          priority: priority
        )
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearFilePriorityOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if selectedTorrentID == torrentID,
        isInspectorPresented || hasMatchingCachedFileStats(for: torrentID)
      {
        await refreshSelectedTorrentInspectorDetails(
          forcePiecesFetch: false,
          forceFileStatsFetch: true
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      clearFilePriorityOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      applyOptimisticFileStats(
        torrentID: torrentID,
        wantedUpdates: [:],
        priorityUpdates: previousPriorityByIndex
      )
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update file priority: %@", redacted),
        style: .error
      )
    }
  }

  final class SafetyCheckLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var didReject = false

    func markRejected() {
      lock.withLock { didReject = true }
    }

    var isRejected: Bool {
      lock.withLock { didReject }
    }
  }

  private func prepareTorrentAdd(
    epoch: Int,
    paused: Bool,
    showSafetyWarning: Bool,
    canEnforceSafety: TorrentAddCheck? = nil
  ) async throws -> SessionConfig? {
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    let latch = SafetyCheckLatch()
    let latchedSafetyCheck: TorrentAddCheck?
    if let canEnforceSafety {
      let check: TorrentAddCheck = {
        if latch.isRejected { return false }
        let allowed = await canEnforceSafety()
        if !allowed {
          latch.markRejected()
        }
        return allowed
      }
      latchedSafetyCheck = check
    } else {
      latchedSafetyCheck = nil
    }
    if let latchedSafetyCheck, !(await latchedSafetyCheck()) {
      throw CancellationError()
    }
    guard !paused, ptSafeModeEnabled else { return nil }
    let verification: (isSafe: Bool, session: SessionConfig?)
    if let latchedSafetyCheck {
      verification = await BackendProfileBinding.withSubmissionCheck(latchedSafetyCheck) {
        await verifyOrEnforcePTSafeModeForActiveTransferWithSession(epoch: epoch)
      }
    } else {
      verification = await verifyOrEnforcePTSafeModeForActiveTransferWithSession(epoch: epoch)
    }
    guard epoch == connectionEpoch else { throw TransmissionRPCError.profileChanged }
    guard verification.isSafe else {
      if latch.isRejected {
        throw CancellationError()
      }
      let error = PTSafeModeGuardError.blockedAdd(
        unsafeProtocols: (verification.session ?? sessionConfig)?.unsafeProtocols ?? []
      )
      // RSS checks for revoked rules and disconnects before reporting the failure.
      if showSafetyWarning {
        showNotice(error.errorDescription ?? error.localizedDescription, style: .warning)
      }
      throw error
    }
    return verification.session
  }

  private struct AddLabelPlan {
    let addLabels: [String]
    let pendingLabels: [String]
    let droppedLabels: [String]
    let droppedRPCVersion: Int?
  }

  private func resolveSessionForLabelCapabilities(
    requestedLabels: [String],
    verifiedSession: SessionConfig?,
    epoch: Int,
    canSubmit: TorrentAddCheck?,
    isCurrent: () -> Bool
  ) async throws -> SessionConfig? {
    if let verifiedSession {
      return verifiedSession
    }
    guard selectedProfile.engine == .transmission, !requestedLabels.isEmpty else {
      return sessionConfig
    }
    if let existing = sessionConfig, existing.rpcVersion > 0 {
      return existing
    }
    let latch = SafetyCheckLatch()
    let latchedCanSubmit: TorrentAddCheck?
    if let canSubmit {
      latchedCanSubmit = {
        if latch.isRejected { return false }
        let allowed = await canSubmit()
        if !allowed {
          latch.markRejected()
        }
        return allowed
      }
    } else {
      latchedCanSubmit = nil
    }
    if let latchedCanSubmit, !(await latchedCanSubmit()) {
      throw CancellationError()
    }
    let sessionGenAtStart = sessionConfigGeneration
    let fetched: SessionConfig
    do {
      if let latchedCanSubmit {
        fetched = try await withBoundClient(for: epoch, isCurrent: isCurrent) { client in
          try await BackendProfileBinding.withSubmissionCheck(latchedCanSubmit) {
            try await client.getSession()
          }
        }
      } else {
        fetched = try await withBoundClient(for: epoch, isCurrent: isCurrent) { client in
          try await client.getSession()
        }
      }
    } catch TransmissionRPCError.profileChanged where latch.isRejected {
      throw CancellationError()
    }
    guard epoch == connectionEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard isCurrent() else {
      throw CancellationError()
    }
    if sessionGenAtStart == sessionConfigGeneration {
      sessionConfigGeneration += 1
      sessionConfig = fetched
    }
    return fetched
  }

  private func resolveAddLabelPlan(
    labels: [String],
    verifiedSession: SessionConfig?,
    epoch: Int,
    canSubmit: TorrentAddCheck?,
    isCurrent: () -> Bool
  ) async throws -> AddLabelPlan {
    let requestedLabels = TorrentLabelUtility.normalizeList(labels)
    let effectiveSession = try await resolveSessionForLabelCapabilities(
      requestedLabels: requestedLabels,
      verifiedSession: verifiedSession,
      epoch: epoch,
      canSubmit: canSubmit,
      isCurrent: isCurrent
    )
    let effectiveSupportsLabels = effectiveSession?.supportsLabels ?? true
    let effectiveSupportsLabelsOnAdd = effectiveSession?.supportsLabelsOnAdd ?? true
    let normalizedLabels = effectiveSupportsLabels ? requestedLabels : []
    let droppedLabels = effectiveSupportsLabels ? [] : requestedLabels
    let droppedRPCVersion =
      droppedLabels.isEmpty
      ? nil
      : (effectiveSession?.rpcVersion).flatMap { $0 > 0 ? $0 : nil }
    return AddLabelPlan(
      addLabels: effectiveSupportsLabelsOnAdd ? normalizedLabels : [],
      pendingLabels: effectiveSupportsLabelsOnAdd ? [] : normalizedLabels,
      droppedLabels: droppedLabels,
      droppedRPCVersion: droppedRPCVersion
    )
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String] = [],
    category: String? = nil,
    autoManaged: Bool? = nil,
    filesUnwanted: [Int] = [],
    refreshAfterAdd: Bool = true,
    showSafetyWarning: Bool = true,
    canEnforceSafety: TorrentAddCheck? = nil,
    canSubmit: TorrentAddCheck? = nil,
    isCurrent: () -> Bool = { true }
  ) async throws -> AddTorrentResult {
    let epoch = connectionEpoch
    let verifiedSession = try await prepareTorrentAdd(
      epoch: epoch,
      paused: paused,
      showSafetyWarning: showSafetyWarning,
      canEnforceSafety: canEnforceSafety
    )
    let labelPlan = try await resolveAddLabelPlan(
      labels: labels,
      verifiedSession: verifiedSession,
      epoch: epoch,
      canSubmit: canSubmit,
      isCurrent: isCurrent
    )
    let addCategory = supportsCategories ? TorrentCategoryUtility.normalizeName(category) : nil
    let addAutoManaged = supportsCategories ? autoManaged : nil
    let importDigest = BatchOperationDigest.forImport(
      sourceKind: "metainfo",
      destinationPath: downloadDir
    )
    let intentItem = BatchOperationItem(
      torrentID: BatchOperationSanitizer.makePendingImportTorrentID(),
      status: .requested,
      evidenceDigest: importDigest,
      updatedAt: nowProvider()
    )
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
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
      result = try await withBoundClient(for: epoch, isCurrent: isCurrent) { client in
        try await client.addTorrent(
          metainfoBase64: metainfoBase64,
          downloadDir: downloadDir,
          paused: paused,
          labels: labelPlan.addLabels,
          category: addCategory,
          autoManaged: addAutoManaged,
          filesUnwanted: filesUnwanted,
          canSubmit: canSubmit
        )
      }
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
    await finalizeAddedTorrent(
      result,
      pendingLabels: labelPlan.pendingLabels,
      droppedLabels: labelPlan.droppedLabels,
      droppedRPCVersion: labelPlan.droppedRPCVersion,
      epoch: epoch,
      refreshAfterAdd: refreshAfterAdd,
      isCurrent: isCurrent
    )
    return result
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String] = [],
    category: String? = nil,
    autoManaged: Bool? = nil,
    refreshAfterAdd: Bool = true,
    showSafetyWarning: Bool = true,
    canEnforceSafety: TorrentAddCheck? = nil,
    canSubmit: TorrentAddCheck? = nil,
    isCurrent: () -> Bool = { true }
  ) async throws -> AddTorrentResult {
    let epoch = connectionEpoch
    let verifiedSession = try await prepareTorrentAdd(
      epoch: epoch,
      paused: paused,
      showSafetyWarning: showSafetyWarning,
      canEnforceSafety: canEnforceSafety
    )
    let labelPlan = try await resolveAddLabelPlan(
      labels: labels,
      verifiedSession: verifiedSession,
      epoch: epoch,
      canSubmit: canSubmit,
      isCurrent: isCurrent
    )
    let addCategory = supportsCategories ? TorrentCategoryUtility.normalizeName(category) : nil
    let addAutoManaged = supportsCategories ? autoManaged : nil
    let extractedID =
      BatchOperationSanitizer.extractInfoHash(fromMagnet: filenameOrMagnet)
      ?? BatchOperationSanitizer.makePendingImportTorrentID()
    let importDigest = BatchOperationDigest.forImport(
      sourceKind: "uri_or_magnet",
      destinationPath: downloadDir
    )
    let intentItem = BatchOperationItem(
      torrentID: extractedID,
      status: .requested,
      evidenceDigest: importDigest,
      updatedAt: nowProvider()
    )
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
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
      result = try await withBoundClient(for: epoch, isCurrent: isCurrent) { client in
        try await client.addTorrent(
          filenameOrMagnet: filenameOrMagnet,
          downloadDir: downloadDir,
          paused: paused,
          labels: labelPlan.addLabels,
          category: addCategory,
          autoManaged: addAutoManaged,
          canSubmit: canSubmit
        )
      }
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
    await finalizeAddedTorrent(
      result,
      pendingLabels: labelPlan.pendingLabels,
      droppedLabels: labelPlan.droppedLabels,
      droppedRPCVersion: labelPlan.droppedRPCVersion,
      epoch: epoch,
      refreshAfterAdd: refreshAfterAdd,
      isCurrent: isCurrent
    )
    return result
  }

  private func finalizeAddedTorrent(
    _ result: AddTorrentResult,
    pendingLabels: [String],
    droppedLabels: [String],
    droppedRPCVersion: Int?,
    epoch: Int,
    refreshAfterAdd: Bool,
    isCurrent: () -> Bool
  ) async {
    guard epoch == connectionEpoch else { return }
    let displayName = SensitiveTextRedactor.redactSensitiveText(result.name)
    if result.isDuplicate {
      showNotice(L10n.format("Already in daemon: %@", displayName), style: .warning)
    } else if !pendingLabels.isEmpty {
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentLabels(ids: [result.id], labels: pendingLabels)
        }
        guard epoch == connectionEpoch, isCurrent() else { return }
        showNotice(L10n.format("Added %@", displayName), style: .success)
      } catch {
        guard epoch == connectionEpoch, isCurrent() else { return }
        if Self.isCancellationOrProfileChange(error) {
          return
        }
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
        showNotice(
          L10n.format("Added %@, but failed to assign labels: %@", displayName, detail),
          style: .warning
        )
      }
    } else if !droppedLabels.isEmpty {
      let redactedLabels = SensitiveTextRedactor.redactSensitiveText(
        droppedLabels.joined(separator: ", ")
      )
      if let droppedRPCVersion, droppedRPCVersion > 0 {
        showNotice(
          L10n.format(
            "Added %@, but labels were skipped (RPC v%lld; requires RPC v16+): %@",
            displayName,
            droppedRPCVersion,
            redactedLabels
          ),
          style: .warning
        )
      } else {
        showNotice(
          L10n.format(
            "Added %@, but labels were skipped (requires RPC v16+): %@",
            displayName,
            redactedLabels
          ),
          style: .warning
        )
      }
    } else {
      showNotice(L10n.format("Added %@", displayName), style: .success)
    }
    guard refreshAfterAdd, epoch == connectionEpoch else { return }
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
    guard epoch == connectionEpoch, isCurrent() else { return }
    selectSingleTorrent(result.id)
  }

  func ensureLabelsSupported() -> Bool {
    guard supportsLabels else {
      showNotice(
        L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"),
        style: .warning
      )
      return false
    }
    return true
  }

  func deduplicatedTorrents(_ targets: [Torrent]) -> [Torrent] {
    var seen = Set<TorrentID>()
    var result: [Torrent] = []
    for torrent in targets where seen.insert(torrent.id).inserted {
      result.append(torrent)
    }
    return result
  }

  private func groupedLabelUpdates(
    for targets: [Torrent],
    transform: (Torrent) -> [String]
  ) -> [(labels: [String], ids: [TorrentID])] {
    var order: [[String]] = []
    var grouped: [[String]: [TorrentID]] = [:]
    for torrent in targets {
      let updated = transform(torrent)
      guard updated != torrent.labels else { continue }
      if grouped[updated] == nil {
        order.append(updated)
        grouped[updated] = [torrent.id]
      } else {
        grouped[updated]?.append(torrent.id)
      }
    }
    return order.compactMap { labels in
      guard let ids = grouped[labels], !ids.isEmpty else { return nil }
      return (labels: labels, ids: ids)
    }
  }

  private func applyCommittedLabelsOptimistically(_ labels: [String], toIDs ids: [TorrentID]) {
    var optimisticByID: [TorrentID: Torrent] = [:]
    optimisticByID.reserveCapacity(ids.count)
    for id in ids {
      if let live = torrentsByID[id] {
        optimisticByID[id] = live.updatingOptimisticFields(labels: labels)
      }
    }
    if !optimisticByID.isEmpty {
      applyOptimisticTorrentUpdates(optimisticByID)
    }
  }

  private func applyCommittedLabelsOptimistically(_ labelsByID: [TorrentID: [String]]) {
    guard !labelsByID.isEmpty else { return }
    var optimisticByID: [TorrentID: Torrent] = [:]
    optimisticByID.reserveCapacity(labelsByID.count)
    for (id, labels) in labelsByID {
      if let live = torrentsByID[id] {
        optimisticByID[id] = live.updatingOptimisticFields(labels: labels)
      }
    }
    if !optimisticByID.isEmpty {
      applyOptimisticTorrentUpdates(optimisticByID)
    }
  }

  private func applyGroupedLabelUpdates(
    _ updates: [(labels: [String], ids: [TorrentID])],
    successMessage: String,
    epoch: Int
  ) async {
    var intentItems: [BatchOperationItem] = []
    var itemIDByTorrentID: [TorrentID: UUID] = [:]
    for group in updates {
      for id in group.ids {
        let live = torrentsByID[id]
        let priorLabels = live?.labels ?? []
        let delta = BatchLabelDelta.makeSafe(prior: priorLabels, target: group.labels)
        let item = BatchOperationItem(
          torrentID: id,
          torrentIdentityKey: live?.stableIdentityKey ?? id.stableIdentityKey,
          status: .requested,
          labelDelta: delta,
          updatedAt: nowProvider()
        )
        itemIDByTorrentID[id] = item.id
        intentItems.append(item)
      }
    }
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .labelChange,
        items: intentItems
      )
    else {
      return
    }

    var itemUpdates: [UUID: BatchOperationItemUpdate] = [:]
    var firstError: Error?
    var succeededGroups = 0
    var failedGroups = 0
    var stagedLabelsByID: [TorrentID: [String]] = [:]
    var aborted = false
    var discardStagedOptimisticUpdates = false
    var abortCategory: BatchFailureCategory = .cancelled

    for group in updates {
      if aborted || epoch != connectionEpoch {
        let reason: BatchFailureCategory =
          epoch == connectionEpoch ? abortCategory : .profileChanged
        for id in group.ids {
          if let itemID = itemIDByTorrentID[id] {
            itemUpdates[itemID] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: reason
            )
          }
        }
        continue
      }
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentLabels(ids: group.ids, labels: group.labels)
        }
        guard epoch == connectionEpoch else {
          for id in group.ids {
            if let itemID = itemIDByTorrentID[id] {
              itemUpdates[itemID] = BatchOperationItemUpdate(
                status: .unknown,
                failureCategory: .profileChanged
              )
            }
          }
          aborted = true
          discardStagedOptimisticUpdates = true
          abortCategory = .profileChanged
          continue
        }
        for id in group.ids {
          stagedLabelsByID[id] = group.labels
          if let itemID = itemIDByTorrentID[id] {
            itemUpdates[itemID] = BatchOperationItemUpdate(
              status: .confirmed,
              failureCategory: nil
            )
          }
        }
        succeededGroups += 1
      } catch {
        let classified = Self.classifyBatchOutcome(for: error)
        for id in group.ids {
          if let itemID = itemIDByTorrentID[id] {
            itemUpdates[itemID] = BatchOperationItemUpdate(
              status: classified.status,
              failureCategory: classified.failureCategory
            )
          }
        }
        if Self.isCancellationOrProfileChange(error) {
          if case TransmissionRPCError.profileChanged = error {
            discardStagedOptimisticUpdates = true
          }
          aborted = true
          abortCategory = classified.failureCategory
          continue
        }
        guard epoch == connectionEpoch else {
          aborted = true
          discardStagedOptimisticUpdates = true
          abortCategory = .profileChanged
          continue
        }
        failedGroups += 1
        if firstError == nil {
          firstError = error
        }
      }
    }

    updateBatchItems(recordID: batchRecord.id, updates: itemUpdates)

    guard epoch == connectionEpoch else { return }
    if !discardStagedOptimisticUpdates {
      applyCommittedLabelsOptimistically(stagedLabelsByID)
    }
    if aborted && firstError == nil {
      return
    }
    if let firstError {
      let rawDetail =
        (firstError as? LocalizedError)?.errorDescription ?? firstError.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      if succeededGroups > 0 {
        showNotice(
          L10n.format(
            "Updated %lld/%lld label groups; %lld failed: %@",
            succeededGroups,
            updates.count,
            failedGroups,
            detail
          ),
          style: .warning
        )
      } else {
        showNotice(L10n.format("Could not update labels: %@", detail), style: .error)
      }
    } else {
      showNotice(successMessage, style: .success)
    }

    refreshGeneration += 1
    if labelMutationWaiters.isEmpty {
      await refresh(forceSessionFetch: false)
    }
  }

  // MARK: - Tracker Mutations

  func addTracker(announce: String, to torrent: Torrent) async throws {
    if let existing = torrentsByID[torrent.id],
      existing.stableIdentityKey != torrent.stableIdentityKey
    {
      let err = TransmissionRPCError.invalidArgument(L10n.string("Torrent is no longer available."))
      showNotice(err.localizedDescription, style: .error)
      throw err
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let plan = try TrackerListBuilder.planAdd(announce: announce, to: liveTorrent.trackerStats)
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }

    let preferTrackerList = supportsTrackerList
    let addedURL = plan.legacyUpdate.trackerAdd?.first ?? announce
    let trackerDigest = BatchOperationDigest.forTrackerChange(action: "add", urls: [addedURL])
    let intentItem = BatchOperationItem(
      torrentID: liveTorrent.id,
      torrentIdentityKey: liveTorrent.stableIdentityKey,
      status: .requested,
      evidenceDigest: trackerDigest,
      updatedAt: nowProvider()
    )
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .trackerEdit,
        items: [intentItem]
      )
    else {
      throw BatchOperationLogError.writeFailed(
        batchHistoryLastError ?? L10n.string("Could not record operation intent.")
      )
    }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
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
      if Self.isCancellationOrProfileChange(error) {
        throw error
      }
      if epoch == connectionEpoch {
        recordRPCError(error)
        let redacted = redactedTrackerError(error)
        let detail =
          (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        showNotice(SensitiveTextRedactor.redactSensitiveText(detail), style: .error)
        throw redacted
      }
      throw redactedTrackerError(error)
    }
    updateBatchItems(
      recordID: batchRecord.id,
      updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
    )

    guard epoch == connectionEpoch else { return }
    let redactedURL = SensitiveTextRedactor.redactTrackerURL(addedURL)
    showNotice(
      L10n.format("Added tracker (%@) to %@", redactedURL, liveTorrent.name),
      style: .success
    )
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
  }

  func replaceTracker(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    newAnnounce: String,
    in torrent: Torrent
  ) async throws {
    if let existing = torrentsByID[torrent.id] {
      guard existing.stableIdentityKey == torrent.stableIdentityKey else {
        let err = TransmissionRPCError.invalidArgument(
          L10n.string("Torrent is no longer available.")
        )
        showNotice(err.localizedDescription, style: .error)
        throw err
      }
    } else if expectedAnnounce != nil {
      let err = TransmissionRPCError.invalidArgument(
        L10n.string("Torrent is no longer available.")
      )
      showNotice(err.localizedDescription, style: .error)
      throw err
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let plan = try TrackerListBuilder.planReplace(
      trackerID: trackerID,
      expectedAnnounce: expectedAnnounce,
      newAnnounce: newAnnounce,
      in: liveTorrent.trackerStats
    )
    guard !plan.isNoOp else { return }
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }

    let preferTrackerList = supportsTrackerList
    let updatedURL = plan.legacyUpdate.trackerReplace?.first?.announce ?? newAnnounce
    let trackerDigest = BatchOperationDigest.forTrackerChange(
      action: "replace",
      urls: [expectedAnnounce ?? "", updatedURL]
    )
    let intentItem = BatchOperationItem(
      torrentID: liveTorrent.id,
      torrentIdentityKey: liveTorrent.stableIdentityKey,
      status: .requested,
      evidenceDigest: trackerDigest,
      updatedAt: nowProvider()
    )
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .trackerEdit,
        items: [intentItem]
      )
    else {
      throw BatchOperationLogError.writeFailed(
        batchHistoryLastError ?? L10n.string("Could not record operation intent.")
      )
    }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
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
      if Self.isCancellationOrProfileChange(error) {
        throw error
      }
      if epoch == connectionEpoch {
        recordRPCError(error)
        let redacted = redactedTrackerError(error)
        let detail =
          (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        showNotice(SensitiveTextRedactor.redactSensitiveText(detail), style: .error)
        throw redacted
      }
      throw redactedTrackerError(error)
    }
    updateBatchItems(
      recordID: batchRecord.id,
      updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
    )

    guard epoch == connectionEpoch else { return }
    let redactedURL = SensitiveTextRedactor.redactTrackerURL(updatedURL)
    showNotice(
      L10n.format("Updated tracker (%@) on %@", redactedURL, liveTorrent.name),
      style: .success
    )
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
  }

  func removeTracker(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    from torrent: Torrent
  ) async {
    if let existing = torrentsByID[torrent.id] {
      guard existing.stableIdentityKey == torrent.stableIdentityKey else {
        showNotice(L10n.string("Torrent is no longer available."), style: .error)
        return
      }
    } else if expectedAnnounce != nil {
      showNotice(L10n.string("Torrent is no longer available."), style: .error)
      return
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let targetTracker = liveTorrent.trackerStats.first(where: { $0.id == trackerID })
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }

    let preferTrackerList = supportsTrackerList
    var activeBatchRecord: BatchOperationRecord?
    do {
      let plan = try TrackerListBuilder.planRemove(
        trackerID: trackerID,
        expectedAnnounce: expectedAnnounce,
        from: liveTorrent.trackerStats
      )
      let removeURL = expectedAnnounce ?? targetTracker?.announce ?? ""
      let trackerDigest = BatchOperationDigest.forTrackerChange(
        action: "remove",
        urls: [removeURL]
      )
      let intentItem = BatchOperationItem(
        torrentID: liveTorrent.id,
        torrentIdentityKey: liveTorrent.stableIdentityKey,
        status: .requested,
        evidenceDigest: trackerDigest,
        updatedAt: nowProvider()
      )
      guard
        let batchRecord = recordBatchIntent(
          profile: selectedProfile,
          kind: .trackerEdit,
          items: [intentItem]
        )
      else {
        return
      }
      activeBatchRecord = batchRecord
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
      updateBatchItems(
        recordID: batchRecord.id,
        updates: Self.uniformBatchItemUpdates(for: batchRecord, status: .confirmed)
      )
      guard epoch == connectionEpoch else { return }
      let redactedURL =
        targetTracker?.redactedAnnounceURL ?? targetTracker?.displayHost ?? L10n.string("Tracker")
      showNotice(
        L10n.format("Removed tracker (%@) from %@", redactedURL, liveTorrent.name),
        style: .success
      )
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    } catch {
      if let batchRecord = activeBatchRecord {
        let classified = Self.classifyBatchOutcome(for: error)
        updateBatchItems(
          recordID: batchRecord.id,
          updates: Self.uniformBatchItemUpdates(
            for: batchRecord,
            status: classified.status,
            failureCategory: classified.failureCategory
          )
        )
      }
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = redactedTrackerError(error)
      let detail = (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
      showNotice(
        L10n.format(
          "Could not remove tracker: %@", SensitiveTextRedactor.redactSensitiveText(detail)),
        style: .error
      )
    }
  }

  @discardableResult
  func applyBatchTrackerReplacement(
    _ preview: BatchTrackerReplacePreview
  ) async -> BatchTrackerReplaceOutcome {
    guard preview.canApply else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: 0,
        updatedTrackerCount: 0,
        failedTorrentCount: 0,
        firstErrorMessage: nil
      )
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: 0,
        updatedTrackerCount: 0,
        failedTorrentCount: 0,
        firstErrorMessage: nil
      )
    }
    var intentItems: [BatchOperationItem] = []
    var itemIDByTorrentID: [TorrentID: UUID] = [:]
    intentItems.reserveCapacity(preview.torrentPlans.count)
    for plan in preview.torrentPlans {
      let live = torrentsByID[plan.torrentID]
      let digest = BatchOperationDigest.forTrackerChange(
        action: "batch_replace",
        urls: plan.replacements.map(\.announce)
      )
      let item = BatchOperationItem(
        torrentID: plan.torrentID,
        torrentIdentityKey: live?.stableIdentityKey ?? plan.torrentID.stableIdentityKey,
        status: .requested,
        evidenceDigest: digest,
        updatedAt: nowProvider()
      )
      itemIDByTorrentID[plan.torrentID] = item.id
      intentItems.append(item)
    }
    guard
      let batchRecord = recordBatchIntent(
        profile: selectedProfile,
        kind: .trackerEdit,
        items: intentItems
      )
    else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: 0,
        updatedTrackerCount: 0,
        failedTorrentCount: 0,
        firstErrorMessage: batchHistoryLastError
      )
    }

    var itemUpdates: [UUID: BatchOperationItemUpdate] = [:]
    defer {
      let remainingCategory: BatchFailureCategory =
        epoch == connectionEpoch ? .cancelled : .profileChanged
      for item in batchRecord.items where itemUpdates[item.id] == nil {
        itemUpdates[item.id] = BatchOperationItemUpdate(
          status: .skipped,
          failureCategory: remainingCategory
        )
      }
      updateBatchItems(recordID: batchRecord.id, updates: itemUpdates)
    }

    var updatedTorrentCount = 0
    var updatedTrackerCount = 0
    var failedTorrentCount = 0
    var firstErrorMessage: String?

    func recordFailure(_ error: Error, torrentCount: Int) {
      failedTorrentCount += torrentCount
      recordRPCError(error)
      if firstErrorMessage == nil {
        let redacted = redactedTrackerError(error)
        let raw = (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        firstErrorMessage = SensitiveTextRedactor.redactSensitiveText(raw)
      }
    }

    func markPlans(
      _ plans: [BatchTrackerReplacePreview.TorrentPlan],
      status: BatchOutcomeStatus,
      failureCategory: BatchFailureCategory? = nil
    ) {
      for plan in plans {
        if let itemID = itemIDByTorrentID[plan.torrentID] {
          itemUpdates[itemID] = BatchOperationItemUpdate(
            status: status,
            failureCategory: failureCategory
          )
        }
      }
    }

    func applySinglePlan(
      _ plan: BatchTrackerReplacePreview.TorrentPlan,
      preferTrackerList: Bool
    ) async -> Bool {
      guard epoch == connectionEpoch else { return false }
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.updateTorrentTrackers(
            ids: [plan.torrentID],
            trackerList: plan.trackerList,
            fallbackUpdate: TorrentTrackerUpdate(trackerReplace: plan.replacements),
            preferTrackerList: preferTrackerList
          )
        }
        guard epoch == connectionEpoch else {
          markPlans([plan], status: .unknown, failureCategory: .profileChanged)
          return false
        }
        markPlans([plan], status: .confirmed)
        updatedTorrentCount += 1
        updatedTrackerCount += plan.replacements.count
      } catch {
        let classified = Self.classifyBatchOutcome(for: error)
        markPlans([plan], status: classified.status, failureCategory: classified.failureCategory)
        guard epoch == connectionEpoch else { return false }
        if Self.isCancellationOrProfileChange(error) {
          return false
        }
        recordFailure(error, torrentCount: 1)
      }
      return true
    }

    if supportsTrackerList {
      let groups = BatchTrackerReplacePlanner.groupedPlansByTrackerList(preview.torrentPlans)
      for group in groups {
        guard epoch == connectionEpoch else {
          return BatchTrackerReplaceOutcome(
            updatedTorrentCount: updatedTorrentCount,
            updatedTrackerCount: updatedTrackerCount,
            failedTorrentCount: failedTorrentCount,
            firstErrorMessage: firstErrorMessage
          )
        }
        if group.plans.count == 1 {
          guard await applySinglePlan(group.plans[0], preferTrackerList: true) else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          continue
        }

        do {
          try await withBoundClient(for: epoch) { client in
            try await client.setTorrentTrackers(
              ids: group.plans.map(\.torrentID),
              update: TorrentTrackerUpdate(trackerList: group.trackerList)
            )
          }
          guard epoch == connectionEpoch else {
            markPlans(group.plans, status: .unknown, failureCategory: .profileChanged)
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          markPlans(group.plans, status: .confirmed)
          updatedTorrentCount += group.plans.count
          updatedTrackerCount += group.plans.reduce(0) { $0 + $1.replacements.count }
        } catch let error as TransmissionRPCError {
          guard epoch == connectionEpoch else {
            let classified = Self.classifyBatchOutcome(for: error)
            markPlans(
              group.plans,
              status: classified.status,
              failureCategory: classified.failureCategory
            )
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          if case .rpcError = error {
            for plan in group.plans {
              guard await applySinglePlan(plan, preferTrackerList: true) else {
                return BatchTrackerReplaceOutcome(
                  updatedTorrentCount: updatedTorrentCount,
                  updatedTrackerCount: updatedTrackerCount,
                  failedTorrentCount: failedTorrentCount,
                  firstErrorMessage: firstErrorMessage
                )
              }
            }
          } else {
            let classified = Self.classifyBatchOutcome(for: error)
            markPlans(
              group.plans,
              status: classified.status,
              failureCategory: classified.failureCategory
            )
            recordFailure(error, torrentCount: group.plans.count)
          }
        } catch is TrackerURLValidationError {
          guard epoch == connectionEpoch else {
            markPlans(group.plans, status: .failed, failureCategory: .validation)
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          for plan in group.plans {
            guard await applySinglePlan(plan, preferTrackerList: false) else {
              return BatchTrackerReplaceOutcome(
                updatedTorrentCount: updatedTorrentCount,
                updatedTrackerCount: updatedTrackerCount,
                failedTorrentCount: failedTorrentCount,
                firstErrorMessage: firstErrorMessage
              )
            }
          }
        } catch {
          let classified = Self.classifyBatchOutcome(for: error)
          markPlans(
            group.plans,
            status: classified.status,
            failureCategory: classified.failureCategory
          )
          guard epoch == connectionEpoch else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          recordFailure(error, torrentCount: group.plans.count)
        }
      }
    } else {
      for plan in preview.torrentPlans {
        guard await applySinglePlan(plan, preferTrackerList: false) else {
          return BatchTrackerReplaceOutcome(
            updatedTorrentCount: updatedTorrentCount,
            updatedTrackerCount: updatedTrackerCount,
            failedTorrentCount: failedTorrentCount,
            firstErrorMessage: firstErrorMessage
          )
        }
      }
    }

    guard epoch == connectionEpoch else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: updatedTorrentCount,
        updatedTrackerCount: updatedTrackerCount,
        failedTorrentCount: failedTorrentCount,
        firstErrorMessage: firstErrorMessage
      )
    }

    if failedTorrentCount == 0 && updatedTorrentCount > 0 {
      showNotice(
        L10n.format(
          "Updated %lld trackers across %lld torrents",
          updatedTrackerCount,
          updatedTorrentCount
        ),
        style: .success
      )
    } else if updatedTorrentCount > 0 && failedTorrentCount > 0 {
      showNotice(
        L10n.format(
          "Updated %lld of %lld torrents (%lld failed): %@",
          updatedTorrentCount,
          preview.torrentPlans.count,
          failedTorrentCount,
          firstErrorMessage ?? ""
        ),
        style: .warning
      )
    } else if let firstErrorMessage {
      showNotice(
        L10n.format("Failed to update trackers: %@", firstErrorMessage),
        style: .error
      )
    }

    if updatedTorrentCount > 0 {
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    }

    return BatchTrackerReplaceOutcome(
      updatedTorrentCount: updatedTorrentCount,
      updatedTrackerCount: updatedTrackerCount,
      failedTorrentCount: failedTorrentCount,
      firstErrorMessage: firstErrorMessage
    )
  }

  private func redactedTrackerError(_ error: Error) -> Error {
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .rpcError(let result):
        return TransmissionRPCError.rpcError(
          result: SensitiveTextRedactor.redactSensitiveText(result)
        )
      case .httpError(let code, let message):
        return TransmissionRPCError.httpError(
          statusCode: code,
          message: message.map(SensitiveTextRedactor.redactSensitiveText)
        )
      case .networkError(let detail):
        return TransmissionRPCError.networkError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .invalidArgument(let detail):
        return TransmissionRPCError.invalidArgument(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .encodingError(let detail):
        return TransmissionRPCError.encodingError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .decodingError(let detail):
        return TransmissionRPCError.decodingError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .addedTorrentFileSelectionFailed(let name, let detail):
        return TransmissionRPCError.addedTorrentFileSelectionFailed(
          name: SensitiveTextRedactor.redactSensitiveText(name),
          detail: SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .invalidURL, .unauthorized, .forbidden, .missingSessionID, .profileChanged:
        return rpcError
      }
    }
    return error
  }

}
