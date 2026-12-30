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
      if effectiveProfile.id == selectedProfile.id {
        // Invalidate any in-flight refresh started before this operation so it cannot commit a
        // pre-operation snapshot with a post-operation lastSuccessfulSyncAt.
        refreshGeneration += 1
      }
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
    let existingRecord = batchOperationRecords.first(where: { $0.id == recordID })
    var affectsSelectedServer = existingRecord?.serverID == selectedProfile.id
    var hasUncertainUpdate = updates.values.contains { $0.status.isUncertain }
    do {
      try batchOperationLogStore.updateItemStatuses(
        recordID: recordID,
        updates: updates,
        now: now
      )
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
      if existingRecord == nil {
        affectsSelectedServer =
          batchOperationRecords.first(where: { $0.id == recordID })?.serverID == selectedProfile.id
      }
    } catch {
      hasUncertainUpdate = true
      if existingRecord == nil {
        affectsSelectedServer = true
      }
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
    if hasUncertainUpdate && affectsSelectedServer {
      // Invalidate any in-flight refresh started before this uncertain outcome so reconciliation
      // cannot accept a pre-operation snapshot as post-operation evidence.
      refreshGeneration += 1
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
      !pendingForceFullSync,
      lastSuccessfulSyncAt != nil
    else {
      return nil
    }
    return torrentsByID
  }

  private func persistReconciliationReport(
    _ report: BatchReconciliationReport,
    originalRecord: BatchOperationRecord,
    now: Date
  ) -> BatchReconciliationReport {
    guard report.hasChanges else { return report }
    do {
      try batchOperationLogStore.replaceRecord(report.updatedRecord, now: now)
      batchHistoryLastError = nil
      batchOperationRecords = batchOperationLogStore.loadAll()
      return report
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      showNotice(
        L10n.format("Could not persist operation history: %@", detail),
        style: .warning
      )
      return BatchReconciliationReport(
        recordID: originalRecord.id,
        updatedRecord: originalRecord,
        itemResults: report.itemResults,
        hasChanges: false,
        canOfferRetry: false
      )
    }
  }

  private func unavailableReconciliationReport(
    for record: BatchOperationRecord
  ) -> BatchReconciliationReport {
    let itemResults = record.items.compactMap { item -> BatchReconciliationItemResult? in
      guard item.status.isUncertain else { return nil }
      return BatchReconciliationItemResult(
        id: item.id,
        torrentID: item.torrentID,
        previousStatus: item.status,
        proposedStatus: item.status,
        proposedFailureCategory: item.failureCategory,
        outcome: .unavailable
      )
    }
    return BatchReconciliationReport(
      recordID: record.id,
      updatedRecord: record,
      itemResults: itemResults,
      hasChanges: false,
      canOfferRetry: false
    )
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
    // Coordinator-written records (parentBatchID != nil) bypass AppState.recordBatchIntent and
    // updateBatchItems, so they cannot rely on cached lastSuccessfulSyncAt to prove freshness.
    let liveTorrents =
      record.parentBatchID == nil ? authoritativeLiveTorrents(for: record.serverID) : nil
    let inventoryCapturedAt = liveTorrents == nil ? nil : lastSuccessfulSyncAt
    let now = nowProvider()
    let report = BatchOperationReconciler.reconcile(
      record: record,
      liveProfile: liveProfile,
      liveTorrentsByID: liveTorrents,
      inventoryCapturedAt: inventoryCapturedAt,
      now: now
    )
    return persistReconciliationReport(report, originalRecord: record, now: now)
  }

  /// Reconciles one pending or unknown record against a fresh, profile-bound daemon fetch.
  @discardableResult
  func reconcileBatchRecordLive(_ recordID: UUID) async -> BatchReconciliationReport? {
    guard let record = batchOperationRecords.first(where: { $0.id == recordID }) else {
      return nil
    }
    let liveProfile = profilesByID[record.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let nowBefore = nowProvider()
    guard record.needsReconciliation else {
      return BatchOperationReconciler.reconcile(
        record: record,
        liveProfile: liveProfile,
        liveTorrentsByID: nil,
        inventoryCapturedAt: nil,
        now: nowBefore
      )
    }
    guard let liveProfile, record.matchesServerBinding(liveProfile) else {
      let report = BatchOperationReconciler.reconcile(
        record: record,
        liveProfile: liveProfile,
        liveTorrentsByID: nil,
        inventoryCapturedAt: nil,
        now: nowBefore
      )
      return persistReconciliationReport(report, originalRecord: record, now: nowBefore)
    }
    guard record.serverID == selectedProfile.id, connectionState.isConnected else {
      return unavailableReconciliationReport(for: record)
    }

    var seen = Set<TorrentID>()
    let targetIDs = record.items.compactMap { item -> TorrentID? in
      guard item.status.isUncertain, item.torrentID.isCanonicalInfoHash else { return nil }
      return seen.insert(item.torrentID).inserted ? item.torrentID : nil
    }
    guard !targetIDs.isEmpty else {
      return unavailableReconciliationReport(for: record)
    }

    let epoch = connectionEpoch
    let fetched: [Torrent]
    do {
      fetched = try await withBoundClient(for: epoch) { client in
        try await DaemonSafetyOperations.fetchFreshTorrentsForLabels(
          ids: targetIDs,
          using: client
        )
      }
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not fetch live state for reconciliation: %@", detail),
        style: .warning
      )
      return unavailableReconciliationReport(for: record)
    }

    guard epoch == connectionEpoch,
      let currentRecord = batchOperationRecords.first(where: { $0.id == recordID }),
      currentRecord.serverID == selectedProfile.id
    else {
      return unavailableReconciliationReport(for: record)
    }
    let currentProfile = profilesByID[currentRecord.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let grouped = Dictionary(grouping: fetched, by: \.id)
    // Fail closed if the daemon returned duplicate entries for any queried canonical hash so a
    // removal can never be falsely confirmed by dropping ambiguous matches.
    let hasDuplicateMatches = grouped.values.contains { $0.count > 1 }
    if hasDuplicateMatches {
      return unavailableReconciliationReport(for: currentRecord)
    }
    if currentRecord.kind == .labelChange,
      grouped.values.contains(where: { $0.first?.hasLabelsEvidence == false })
    {
      return unavailableReconciliationReport(for: currentRecord)
    }
    var uniqueByID: [TorrentID: Torrent] = [:]
    uniqueByID.reserveCapacity(grouped.count)
    for (id, matches) in grouped {
      if let only = matches.first {
        uniqueByID[id] = only
      }
    }

    let nowAfter = nowProvider()
    let report = BatchOperationReconciler.reconcile(
      record: currentRecord,
      liveProfile: currentProfile,
      liveTorrentsByID: uniqueByID,
      inventoryCapturedAt: nil,
      now: nowAfter
    )
    return persistReconciliationReport(report, originalRecord: currentRecord, now: nowAfter)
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

  private struct FreshUndoTorrentFetch: Sendable {
    let uniqueByID: [TorrentID: Torrent]
    let unverifiedIDs: Set<TorrentID>
  }

  private struct LabelUndoGroupEntry {
    let undoItem: BatchOperationItem
    let originalItemID: UUID
    let torrentID: TorrentID
    let expectedCurrentLabels: [String]
  }

  private static func undoSkipFailureCategory(
    for reason: BatchLabelUndoBlockReason?
  ) -> BatchFailureCategory {
    switch reason {
    case .torrentMissing:
      return .missingItem
    case .stateDiverged, .torrentIdentityChanged, .alreadyUndone, .notConfirmed:
      return .staleTarget
    case .serverMissing, .serverIdentityChanged, .engineUnsupported:
      return .profileChanged
    default:
      return .unverifiedTarget
    }
  }

  private func fetchFreshUndoTorrents(
    ids: [TorrentID],
    epoch: Int
  ) async throws -> FreshUndoTorrentFetch {
    var seen = Set<TorrentID>()
    let uniqueIDs = ids.filter { seen.insert($0).inserted }
    guard !uniqueIDs.isEmpty else {
      return FreshUndoTorrentFetch(uniqueByID: [:], unverifiedIDs: [])
    }
    let fetched = try await withBoundClient(for: epoch) { client in
      try await DaemonSafetyOperations.fetchFreshTorrentsForLabels(
        ids: uniqueIDs,
        using: client
      )
    }
    let grouped = Dictionary(grouping: fetched, by: \.id)
    var uniqueByID: [TorrentID: Torrent] = [:]
    uniqueByID.reserveCapacity(grouped.count)
    var unverifiedIDs = Set<TorrentID>()
    for (id, matches) in grouped {
      if matches.count == 1, let only = matches.first, only.hasLabelsEvidence {
        uniqueByID[id] = only
      } else {
        unverifiedIDs.insert(id)
      }
    }
    return FreshUndoTorrentFetch(uniqueByID: uniqueByID, unverifiedIDs: unverifiedIDs)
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
    guard authoritativeLiveTorrents(for: originalRecord.serverID) != nil,
      supportsLabels
    else {
      showNotice(
        L10n.string("Connect to the original server to undo this label change."),
        style: .warning
      )
      return false
    }

    let candidateIDs = preview.eligibleItems.map(\.torrentID)
    guard !candidateIDs.isEmpty else {
      showNotice(
        L10n.string("Cannot undo: live labels or torrent identity changed since preview."),
        style: .warning
      )
      return false
    }

    // Fetch current labels directly from the daemon rather than relying on synced torrentsByID.
    let initialFetch: FreshUndoTorrentFetch
    do {
      initialFetch = try await fetchFreshUndoTorrents(ids: candidateIDs, epoch: epoch)
    } catch {
      if Self.isCancellationOrProfileChange(error) {
        showNotice(
          L10n.string("Server endpoint or credentials changed since this edit."),
          style: .warning
        )
      } else {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        showNotice(
          L10n.format("Could not verify current labels on the server: %@", detail),
          style: .warning
        )
      }
      return false
    }

    guard epoch == connectionEpoch,
      let currentRecord = batchOperationRecords.first(where: { $0.id == preview.recordID }),
      currentRecord.serverID == selectedProfile.id,
      let currentProfile = profilesByID[currentRecord.serverID],
      currentRecord.matchesServerBinding(currentProfile),
      supportsLabels
    else {
      showNotice(
        L10n.string("Server endpoint or credentials changed since this edit."),
        style: .warning
      )
      return false
    }

    let freshPreview = BatchOperationReconciler.buildLabelUndoPreview(
      for: currentRecord,
      liveProfile: currentProfile,
      liveTorrentsByID: initialFetch.uniqueByID,
      labelsSupported: supportsLabels
    )
    let freshPreviewByItemID = Dictionary(
      uniqueKeysWithValues: freshPreview.items.map { ($0.id, $0) }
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

    let readyItemIDs = Set(readyItems.map(\.id))
    let initialSkipped: [(previewItem: BatchLabelUndoItemPreview, category: BatchFailureCategory)] =
      preview.eligibleItems.compactMap { item in
        guard !readyItemIDs.contains(item.id) else { return nil }
        let category: BatchFailureCategory
        if initialFetch.unverifiedIDs.contains(item.torrentID) {
          category = .unverifiedTarget
        } else if let freshItem = freshPreviewByItemID[item.id] {
          category = Self.undoSkipFailureCategory(for: freshItem.blockReason)
        } else {
          category = .staleTarget
        }
        return (item, category)
      }

    var intentItems: [BatchOperationItem] = []
    var originalItemIDByUndoItemID: [UUID: UUID] = [:]
    intentItems.reserveCapacity(readyItems.count + initialSkipped.count)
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
    for skipped in initialSkipped {
      let safeDelta: BatchLabelDelta?
      if skipped.category == .staleTarget,
        let freshItem = freshPreviewByItemID[skipped.previewItem.id]
      {
        safeDelta = BatchLabelDelta.makeSafe(
          prior: freshItem.currentLabels,
          target: skipped.previewItem.revertToLabels
        )
      } else {
        safeDelta = nil
      }
      intentItems.append(
        BatchOperationItem(
          torrentID: skipped.previewItem.torrentID,
          status: .skipped,
          failureCategory: skipped.category,
          labelDelta: safeDelta,
          updatedAt: nowProvider()
        )
      )
    }

    guard
      let undoRecord = recordBatchIntent(
        profile: currentProfile,
        kind: .labelChange,
        items: intentItems,
        isUndoRecord: true,
        undoneFromRecordID: currentRecord.id
      )
    else {
      return false
    }

    // Group undo requests by target revert labels.
    var order: [[String]] = []
    var grouped: [[String]: [LabelUndoGroupEntry]] = [:]
    for (index, item) in readyItems.enumerated() {
      let undoItem = undoRecord.items[index]
      let target = item.revertToLabels
      let entry = LabelUndoGroupEntry(
        undoItem: undoItem,
        originalItemID: item.id,
        torrentID: item.torrentID,
        expectedCurrentLabels: item.currentLabels
      )
      if grouped[target] == nil {
        order.append(target)
        grouped[target] = [entry]
      } else {
        grouped[target]?.append(entry)
      }
    }

    var undoUpdates: [UUID: BatchOperationItemUpdate] = [:]
    var originalUpdates: [UUID: BatchOperationItemUpdate] = [:]
    var stagedLabelsByID: [TorrentID: [String]] = [:]
    var hadFailure = !initialSkipped.isEmpty
    var stoppedEarly = false
    let undoneTimestamp = nowProvider()

    for (groupIndex, targetLabels) in order.enumerated() {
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

      guard let activeRecord = batchOperationRecords.first(where: { $0.id == preview.recordID }),
        activeRecord.serverID == selectedProfile.id,
        let activeProfile = profilesByID[activeRecord.serverID],
        activeRecord.matchesServerBinding(activeProfile),
        supportsLabels
      else {
        stoppedEarly = true
        hadFailure = true
        for entry in entries {
          undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
            status: .skipped,
            failureCategory: .profileChanged
          )
        }
        continue
      }

      var verifiedEntries = entries
      // Re-fetch live labels before subsequent groups in case edits occurred while in flight.
      if groupIndex > 0 {
        let groupFetch: FreshUndoTorrentFetch
        do {
          groupFetch = try await fetchFreshUndoTorrents(
            ids: entries.map(\.torrentID),
            epoch: epoch
          )
        } catch {
          hadFailure = true
          if Self.isCancellationOrProfileChange(error) {
            stoppedEarly = true
            let category = BatchFailureCategory.classify(error: error)
            for entry in entries {
              undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
                status: .skipped,
                failureCategory: category
              )
            }
          } else {
            for entry in entries {
              undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
                status: .skipped,
                failureCategory: .unverifiedTarget
              )
            }
          }
          continue
        }

        guard epoch == connectionEpoch,
          let latestRecord = batchOperationRecords.first(where: { $0.id == preview.recordID }),
          latestRecord.serverID == selectedProfile.id,
          let latestProfile = profilesByID[latestRecord.serverID],
          latestRecord.matchesServerBinding(latestProfile),
          supportsLabels
        else {
          stoppedEarly = true
          hadFailure = true
          for entry in entries {
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: .profileChanged
            )
          }
          continue
        }

        let groupPreview = BatchOperationReconciler.buildLabelUndoPreview(
          for: latestRecord,
          liveProfile: latestProfile,
          liveTorrentsByID: groupFetch.uniqueByID,
          labelsSupported: supportsLabels
        )
        let previewByItemID = Dictionary(
          uniqueKeysWithValues: groupPreview.items.map { ($0.id, $0) }
        )
        verifiedEntries = []
        verifiedEntries.reserveCapacity(entries.count)
        for entry in entries {
          if groupFetch.unverifiedIDs.contains(entry.torrentID) {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: .unverifiedTarget
            )
            continue
          }
          guard let itemPreview = previewByItemID[entry.originalItemID] else {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: .staleTarget
            )
            continue
          }
          if itemPreview.isEligible && itemPreview.revertToLabels == targetLabels {
            verifiedEntries.append(entry)
          } else {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: Self.undoSkipFailureCategory(for: itemPreview.blockReason)
            )
          }
        }
        guard !verifiedEntries.isEmpty else { continue }
      }

      let expectedLabelsByID: [TorrentID: [String]] = Dictionary(
        verifiedEntries.map { ($0.torrentID, $0.expectedCurrentLabels) },
        uniquingKeysWith: { _, latest in latest }
      )
      do {
        let writeResult = try await withBoundClient(for: epoch) { client in
          try await DaemonSafetyOperations.replaceVerifiedLabels(
            expectedLabelsByID: expectedLabelsByID,
            newLabels: targetLabels,
            using: client
          )
        }
        guard epoch == connectionEpoch else {
          stoppedEarly = true
          hadFailure = true
          for entry in verifiedEntries {
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .unknown,
              failureCategory: .profileChanged
            )
          }
          continue
        }
        let appliedSet = Set(writeResult.appliedIDs)
        for entry in verifiedEntries {
          if let skipCategory = writeResult.skippedByID[entry.torrentID] {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: skipCategory
            )
            continue
          }
          guard appliedSet.contains(entry.torrentID) else {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: .unverifiedTarget
            )
            continue
          }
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
        for entry in verifiedEntries {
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
