import Foundation
import PurePTCore

extension AppState {
  // MARK: - Batch Operation History & Reconciliation

  /// Number of retained records that still contain `requested` or `unknown` outcomes.
  var pendingBatchReconciliationCount: Int {
    batchOperationRecords.filter(\.needsReconciliation).count
  }

  /// Opens the Operation History sheet if no other blocking modal is presented.
  func openBatchHistorySheet() {
    guard !isAnyModalSheetPresented || isBatchHistorySheetPresented else { return }
    isBatchHistorySheetPresented = true
    requestMainWindowFocus()
  }

  /// Reloads retained batch operation records and retention bounds from the configured store.
  func reloadBatchOperationHistory() {
    batchHistoryRetention = batchOperationLogStore.loadRetentionPolicy()
    batchOperationRecords = batchOperationLogStore.loadAll()
  }

  /// Resolves a torrent's display name from live state only, never from persisted history.
  func resolveLiveTorrentDisplayName(for item: BatchOperationItem, serverID: UUID) -> String? {
    guard selectedProfile.id == serverID,
      let live = torrentsByID[item.torrentID],
      live.stableIdentityKey == item.torrentIdentityKey
    else {
      return nil
    }
    return SensitiveTextRedactor.redactSensitiveText(live.name)
  }

  /// Resolves a server profile's display name from live configured profiles.
  func resolveLiveServerDisplayName(for serverID: UUID) -> String {
    guard let profile = profilesByID[serverID] else {
      return L10n.string("Removed Server")
    }
    return SensitiveTextRedactor.redactSensitiveText(profile.name)
  }

  /// Records write-ahead intent *before* dispatching server RPCs; returns `nil` on write failure.
  @discardableResult
  func recordBatchIntent(
    profile: ServerProfile,
    kind: BatchOperationKind,
    items: [BatchOperationItem],
    parentBatchID: UUID? = nil,
    isUndoRecord: Bool = false,
    undoneFromRecordID: UUID? = nil
  ) -> BatchOperationRecord? {
    guard !items.isEmpty else { return nil }
    let effectiveProfile =
      resolvedFleetServerBinding(for: profile)?.effectiveProfile
      ?? effectiveConnectionProfile(for: profile)
    let now = nowProvider()
    let record = BatchOperationRecord(
      createdAt: now,
      updatedAt: now,
      serverID: effectiveProfile.id,
      serverEngine: effectiveProfile.engine,
      serverConnectionToken: effectiveProfile.fleetConnectionToken,
      kind: kind,
      items: items,
      parentBatchID: parentBatchID,
      isUndoRecord: isUndoRecord,
      undoneFromRecordID: undoneFromRecordID
    )
    do {
      try batchOperationLogStore.recordIntent(record, now: now)
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
      return record
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      showNotice(
        L10n.format("Could not record operation intent; action stopped: %@", detail),
        style: .warning
      )
      return nil
    }
  }

  /// Updates recorded item outcomes without throwing or repeating any server action on failure.
  func updateBatchItems(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate]
  ) {
    guard !updates.isEmpty else { return }
    let now = nowProvider()
    do {
      try batchOperationLogStore.updateItemStatuses(
        recordID: recordID,
        updates: updates,
        now: now
      )
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      // Flag missing post-submit evidence as unknown in memory so the UI never claims success.
      if let index = batchOperationRecords.firstIndex(where: { $0.id == recordID }) {
        var record = batchOperationRecords[index]
        for itemIndex in record.items.indices {
          let itemID = record.items[itemIndex].id
          guard updates[itemID] != nil else { continue }
          record.items[itemIndex].status = .unknown
          record.items[itemIndex].failureCategory = .loggingFailed
          record.items[itemIndex].updatedAt = now
        }
        record.updatedAt = now
        batchOperationRecords[index] = record
      }
      showNotice(
        L10n.format(
          "Operation submitted, but failed to persist outcome (marked unknown): %@",
          detail
        ),
        style: .warning
      )
    }
  }

  /// Builds a status update dictionary for all items in `record`.
  static func uniformBatchItemUpdates(
    for record: BatchOperationRecord,
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory? = nil,
    resolvedTorrentID: TorrentID? = nil
  ) -> [UUID: BatchOperationItemUpdate] {
    var updates: [UUID: BatchOperationItemUpdate] = [:]
    updates.reserveCapacity(record.items.count)
    for item in record.items {
      updates[item.id] = BatchOperationItemUpdate(
        status: status,
        failureCategory: failureCategory,
        resolvedTorrentID: resolvedTorrentID
      )
    }
    return updates
  }

  /// Classifies a thrown RPC error into an outcome status and allowlisted failure category.
  static func classifyBatchOutcome(
    for error: any Error
  ) -> (status: BatchOutcomeStatus, failureCategory: BatchFailureCategory) {
    if error is PTSafeModeGuardError {
      return (.failed, .ptSafeBlocked)
    }
    let category = BatchFailureCategory.classify(error: error)
    let status: BatchOutcomeStatus = category.isUncertainAfterDispatch ? .unknown : .failed
    return (status, category)
  }

  private func authoritativeLiveTorrents(for serverID: UUID) -> [TorrentID: Torrent]? {
    guard selectedProfile.id == serverID,
      connectionState.isConnected,
      hasCompletedFullTorrentSync,
      lastSuccessfulSyncAt != nil
    else {
      return nil
    }
    return torrentsByID
  }

  /// Reconciles one pending or unknown record against live state when server identity matches.
  @discardableResult
  func reconcileBatchRecord(_ recordID: UUID) -> BatchReconciliationReport? {
    guard let record = batchOperationRecords.first(where: { $0.id == recordID }) else {
      return nil
    }
    let liveProfile = profilesByID[record.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let liveTorrents = authoritativeLiveTorrents(for: record.serverID)
    let now = nowProvider()
    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: liveProfile,
      liveTorrentsByID: liveTorrents,
      now: now
    )
    if report.hasChanges {
      do {
        try batchOperationLogStore.replaceRecord(report.updatedRecord, now: now)
        batchHistoryLastError = nil
        batchOperationRecords = batchOperationLogStore.loadAll()
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        batchHistoryLastError = detail
        showNotice(
          L10n.format("Could not persist operation history: %@", detail),
          style: .warning
        )
        return BatchReconciliationReport(
          recordID: record.id,
          updatedRecord: record,
          itemResults: report.itemResults,
          hasChanges: false,
          canOfferRetry: false
        )
      }
    }
    return report
  }

  /// Reconciles every retained record containing `requested` or `unknown` outcomes.
  @discardableResult
  func reconcileAllPendingBatchRecords() -> Int {
    let targetIDs = batchOperationRecords.filter(\.needsReconciliation).map(\.id)
    var updatedCount = 0
    for id in targetIDs {
      if let report = reconcileBatchRecord(id), report.hasChanges {
        updatedCount += 1
      }
    }
    return updatedCount
  }

  /// Evaluates whether explicitly failed items in `record` may be offered for retry.
  func retryEligibility(for record: BatchOperationRecord) -> BatchRetryEligibility {
    let liveProfile = profilesByID[record.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    return BatchOperationReconciler.retryEligibility(
      for: record,
      liveProfile: liveProfile
    )
  }

  /// Builds a P1 verified label undo preview for `recordID` against live state.
  func prepareLabelUndoPreview(for recordID: UUID) -> BatchLabelUndoPreview? {
    guard let record = batchOperationRecords.first(where: { $0.id == recordID }) else {
      return nil
    }
    let liveProfile = profilesByID[record.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let liveTorrents = authoritativeLiveTorrents(for: record.serverID)
    let labelsOK: Bool
    if liveTorrents != nil {
      labelsOK = supportsLabels
    } else {
      labelsOK = liveProfile?.engine == .qbittorrent || supportsLabels
    }
    let preview = BatchOperationReconciler.buildLabelUndoPreview(
      for: record,
      liveProfile: liveProfile,
      liveTorrentsByID: liveTorrents,
      labelsSupported: labelsOK
    )
    return preview
  }

  /// Re-validates server identity, torrent identity, and live labels before applying a label undo.
  @discardableResult
  func applyLabelUndo(preview: BatchLabelUndoPreview) async -> Bool {
    guard let initialRecord = batchOperationRecords.first(where: { $0.id == preview.recordID })
    else {
      showNotice(L10n.string("Operation history record not found."), style: .warning)
      return false
    }
    guard initialRecord.serverID == selectedProfile.id,
      connectionState.isConnected,
      hasCompletedFullTorrentSync,
      supportsLabels
    else {
      showNotice(
        L10n.string("Connect to the original server to undo this label change."),
        style: .warning
      )
      return false
    }
    let epoch = connectionEpoch
    return await withSerializedLabelMutation(epoch: epoch, defaultResult: false) {
      await performSerializedLabelUndo(preview: preview, epoch: epoch)
    }
  }

  private func performSerializedLabelUndo(
    preview: BatchLabelUndoPreview,
    epoch: Int
  ) async -> Bool {
    guard let originalRecord = batchOperationRecords.first(where: { $0.id == preview.recordID })
    else {
      showNotice(L10n.string("Operation history record not found."), style: .warning)
      return false
    }
    guard epoch == connectionEpoch,
      originalRecord.serverID == selectedProfile.id,
      let rawProfile = profilesByID[originalRecord.serverID],
      let liveProfile = resolvedFleetServerBinding(for: rawProfile)?.effectiveProfile,
      originalRecord.matchesServerBinding(liveProfile)
    else {
      showNotice(
        L10n.string("Server endpoint or credentials changed since this edit."),
        style: .warning
      )
      return false
    }
    guard let authoritativeTorrents = authoritativeLiveTorrents(for: originalRecord.serverID),
      supportsLabels
    else {
      showNotice(
        L10n.string("Connect to the original server to undo this label change."),
        style: .warning
      )
      return false
    }

    // Re-evaluate eligibility immediately before dispatch to guard against out-of-band edits.
    let freshPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: originalRecord,
      liveProfile: liveProfile,
      liveTorrentsByID: authoritativeTorrents,
      labelsSupported: supportsLabels
    )
    let requestedIDs = Set(preview.eligibleItems.map(\.id))
    let readyItems = freshPreview.eligibleItems.filter { requestedIDs.contains($0.id) }
    guard !readyItems.isEmpty else {
      showNotice(
        L10n.string("Cannot undo: live labels or torrent identity changed since preview."),
        style: .warning
      )
      return false
    }

    var intentItems: [BatchOperationItem] = []
    var originalItemIDByUndoItemID: [UUID: UUID] = [:]
    intentItems.reserveCapacity(readyItems.count)
    for item in readyItems {
      let delta = BatchLabelDelta.makeSafe(prior: item.currentLabels, target: item.revertToLabels)
      let undoItem = BatchOperationItem(
        torrentID: item.torrentID,
        status: .requested,
        labelDelta: delta,
        updatedAt: nowProvider()
      )
      originalItemIDByUndoItemID[undoItem.id] = item.id
      intentItems.append(undoItem)
    }

    guard
      let undoRecord = recordBatchIntent(
        profile: liveProfile,
        kind: .labelChange,
        items: intentItems,
        isUndoRecord: true,
        undoneFromRecordID: originalRecord.id
      )
    else {
      return false
    }

    // Group undo requests by target revert labels.
    var order: [[String]] = []
    var grouped: [[String]: [(undoItem: BatchOperationItem, torrentID: TorrentID)]] = [:]
    for (index, item) in readyItems.enumerated() {
      let undoItem = undoRecord.items[index]
      let target = item.revertToLabels
      if grouped[target] == nil {
        order.append(target)
        grouped[target] = [(undoItem, item.torrentID)]
      } else {
        grouped[target]?.append((undoItem, item.torrentID))
      }
    }

    var undoUpdates: [UUID: BatchOperationItemUpdate] = [:]
    var originalUpdates: [UUID: BatchOperationItemUpdate] = [:]
    var stagedLabelsByID: [TorrentID: [String]] = [:]
    var hadFailure = false
    var stoppedEarly = false
    let undoneTimestamp = nowProvider()

    for targetLabels in order {
      guard let entries = grouped[targetLabels], !entries.isEmpty else { continue }
      if stoppedEarly || epoch != connectionEpoch {
        stoppedEarly = true
        hadFailure = true
        for entry in entries {
          undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
            status: .skipped,
            failureCategory: epoch == connectionEpoch ? .cancelled : .profileChanged
          )
        }
        continue
      }
      let ids = entries.map(\.torrentID)
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentLabels(ids: ids, labels: targetLabels)
        }
        guard epoch == connectionEpoch else {
          stoppedEarly = true
          hadFailure = true
          for entry in entries {
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .unknown,
              failureCategory: .profileChanged
            )
          }
          continue
        }
        for entry in entries {
          stagedLabelsByID[entry.torrentID] = targetLabels
          undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
            status: .confirmed,
            failureCategory: nil
          )
          if let originalItemID = originalItemIDByUndoItemID[entry.undoItem.id] {
            originalUpdates[originalItemID] = BatchOperationItemUpdate(
              status: .confirmed,
              failureCategory: nil,
              isUndone: true,
              undoneAt: undoneTimestamp
            )
          }
        }
      } catch {
        let classified = Self.classifyBatchOutcome(for: error)
        hadFailure = true
        for entry in entries {
          undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
            status: classified.status,
            failureCategory: classified.failureCategory
          )
        }
        if Self.isCancellationOrProfileChange(error) {
          stoppedEarly = true
        }
      }
    }

    updateBatchItems(recordID: undoRecord.id, updates: undoUpdates)
    if !originalUpdates.isEmpty {
      updateBatchItems(recordID: originalRecord.id, updates: originalUpdates)
    }

    if epoch == connectionEpoch && !stagedLabelsByID.isEmpty {
      var optimisticByID: [TorrentID: Torrent] = [:]
      for (id, labels) in stagedLabelsByID {
        if let live = torrentsByID[id] {
          optimisticByID[id] = live.updatingOptimisticFields(labels: labels)
        }
      }
      if !optimisticByID.isEmpty {
        applyOptimisticTorrentUpdates(optimisticByID)
      }
      refreshGeneration += 1
    }

    if !hadFailure && !stoppedEarly && epoch == connectionEpoch && !stagedLabelsByID.isEmpty {
      showNotice(
        L10n.format("Reverted labels on %lld torrent(s)", stagedLabelsByID.count),
        style: .success
      )
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false)
      }
      return true
    } else if !stagedLabelsByID.isEmpty && epoch == connectionEpoch {
      showNotice(
        L10n.format(
          "Reverted labels on %lld torrent(s); some items did not complete",
          stagedLabelsByID.count
        ),
        style: .warning
      )
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false)
      }
      return false
    } else {
      showNotice(L10n.string("Could not revert labels; check Operation History."), style: .error)
      return false
    }
  }

  /// Updates the retention policy and immediately prunes records exceeding the new bounds.
  func updateBatchHistoryRetention(_ policy: BatchHistoryRetentionPolicy) {
    let clamped = policy.clamped
    do {
      try batchOperationLogStore.updateRetentionPolicy(clamped, now: nowProvider())
      batchHistoryLastError = nil
      batchHistoryRetention = batchOperationLogStore.loadRetentionPolicy()
      batchOperationRecords = batchOperationLogStore.loadAll()
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      showNotice(
        L10n.format("Could not update operation history retention: %@", detail),
        style: .warning
      )
    }
  }

  /// Clears all retained operation history records.
  func clearBatchHistory() {
    do {
      try batchOperationLogStore.clearAll()
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
      pendingLabelUndoPreview = nil
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      showNotice(
        L10n.format("Could not clear operation history: %@", detail),
        style: .warning
      )
    }
  }

  /// Removes records older than `maxAgeDays` under the active retention policy.
  func pruneExpiredBatchHistory() {
    do {
      try batchOperationLogStore.pruneExpired(now: nowProvider())
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
    }
  }
}
