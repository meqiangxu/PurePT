import Foundation
import PurePTCore

extension AppState {
  // MARK: - Batch Operation History & Reconciliation

  /// Number of retained records that still contain `requested` or `unknown` outcomes.
  var pendingBatchReconciliationCount: Int {
    batchOperationRecords.filter(\.needsReconciliation).count
  }

  /// True while a single-record or bulk live history reconciliation is in flight.
  var isAnyBatchHistoryReconciling: Bool {
    isReconcilingAllBatchRecords || !reconcilingBatchRecordIDs.isEmpty
  }

  /// True while `recordID` is blocked by an in-flight row or bulk live reconciliation.
  func isReconcilingBatchRecord(_ recordID: UUID) -> Bool {
    isReconcilingAllBatchRecords || reconcilingBatchRecordIDs.contains(recordID)
  }

  /// Clears any inline reconciliation feedback shown in Operation History.
  func clearBatchHistoryReconciliationNotice() {
    batchHistoryReconciliationNotice = nil
  }

  private func setBatchHistoryReconciliationNotice(
    _ message: String,
    style: ActionNotice.Style
  ) {
    let redacted = SensitiveTextRedactor.redactSensitiveText(message)
    batchHistoryReconciliationNotice = ActionNotice(message: redacted, style: style)
    showNotice(redacted, style: style)
  }

  /// Opens the Operation History sheet if no other blocking modal is presented.
  func openBatchHistorySheet() {
    guard !isAnyModalSheetPresented || isBatchHistorySheetPresented else { return }
    batchHistoryReconciliationNotice = nil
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
  @discardableResult
  func updateBatchItems(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    markUnknownOnFailure: Bool = true
  ) -> Bool {
    guard !updates.isEmpty else { return true }
    let now = nowProvider()
    let existingRecord = batchOperationRecords.first(where: { $0.id == recordID })
    var affectsSelectedServer = existingRecord?.serverID == selectedProfile.id
    var hasUncertainUpdate = updates.values.contains { $0.status.isUncertain }
    let persisted: Bool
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
      persisted = true
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      batchHistoryLastError = detail
      if markUnknownOnFailure {
        hasUncertainUpdate = true
        if existingRecord == nil {
          affectsSelectedServer = true
        }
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
      } else {
        showNotice(
          L10n.format("Could not persist operation history: %@", detail),
          style: .warning
        )
      }
      persisted = false
    }
    if hasUncertainUpdate && affectsSelectedServer {
      // Invalidate any in-flight refresh started before this uncertain outcome so reconciliation
      // cannot accept a pre-operation snapshot as post-operation evidence.
      refreshGeneration += 1
    }
    return persisted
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

  private enum BatchReconciliationFeedback {
    case missingRecord
    case nothingPending
    case serverChanged
    case serverNotSelected(serverName: String)
    case serverDisconnected(serverName: String)
    case manualVerificationRequired
    case nonCanonicalIDs
    case serverChangedDuringCheck
    case fetchFailed(detail: String)
    case ambiguousResponse
    case missingLabelsEvidence
    case persistenceFailed(detail: String)
    case evaluated(confirmed: Int, failed: Int, remaining: Int, manualOnly: Bool)

    var notice: (message: String, style: ActionNotice.Style)? {
      switch self {
      case .missingRecord, .nothingPending:
        return nil
      case .serverChanged:
        return (
          L10n.string("Server profile changed or was removed; outcomes cannot be verified."),
          .warning
        )
      case .serverNotSelected(let serverName):
        return (
          L10n.format("Select %@ and connect to reconcile this record.", serverName),
          .warning
        )
      case .serverDisconnected(let serverName):
        return (
          L10n.format("Connect to %@ to reconcile this record.", serverName),
          .warning
        )
      case .manualVerificationRequired:
        return (
          L10n.string(
            "This operation cannot be verified automatically; check the server directly."),
          .info
        )
      case .nonCanonicalIDs:
        return (
          L10n.string(
            "Cannot verify items without a canonical infohash; check the server directly."
          ),
          .warning
        )
      case .serverChangedDuringCheck:
        return (
          L10n.string("Server changed during reconciliation; no outcomes were updated."),
          .warning
        )
      case .fetchFailed(let detail):
        return (
          L10n.format("Could not fetch live state for reconciliation: %@", detail),
          .warning
        )
      case .ambiguousResponse:
        return (
          L10n.string("Live response was ambiguous; could not verify this record."),
          .warning
        )
      case .missingLabelsEvidence:
        return (
          L10n.string("Server did not return tag data needed to verify this label change."),
          .warning
        )
      case .persistenceFailed(let detail):
        return (
          L10n.format("Could not persist operation history: %@", detail),
          .warning
        )
      case .evaluated(let confirmed, let failed, let remaining, let manualOnly):
        if confirmed > 0 || failed > 0 {
          if remaining == 0 {
            let style: ActionNotice.Style = failed == 0 ? .success : .info
            return (
              L10n.format("Reconciled: %lld confirmed, %lld failed.", confirmed, failed),
              style
            )
          }
          return (
            L10n.format(
              "Reconciled: %lld confirmed, %lld failed, %lld still need attention.",
              confirmed,
              failed,
              remaining
            ),
            .warning
          )
        }
        if manualOnly {
          return (
            L10n.string(
              "This operation cannot be verified automatically; check the server directly."
            ),
            .info
          )
        }
        return (
          L10n.string("No outcomes could be verified from live server state."),
          .warning
        )
      }
    }
  }

  /// Reconciles one pending or unknown record against a fresh, profile-bound daemon fetch.
  @discardableResult
  func reconcileBatchRecordLive(_ recordID: UUID) async -> BatchReconciliationReport? {
    guard !isReconcilingAllBatchRecords, !reconcilingBatchRecordIDs.contains(recordID) else {
      return nil
    }
    reconcilingBatchRecordIDs.insert(recordID)
    defer { reconcilingBatchRecordIDs.remove(recordID) }

    batchHistoryReconciliationNotice = nil
    let result = await reconcileBatchRecordLiveInternal(recordID)
    if let notice = result.feedback.notice {
      setBatchHistoryReconciliationNotice(notice.message, style: notice.style)
    }
    return result.report
  }

  private func reconcileBatchRecordLiveInternal(
    _ recordID: UUID
  ) async -> (report: BatchReconciliationReport?, feedback: BatchReconciliationFeedback) {
    guard let record = batchOperationRecords.first(where: { $0.id == recordID }) else {
      return (nil, .missingRecord)
    }
    let liveProfile = profilesByID[record.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let nowBefore = nowProvider()
    guard record.needsReconciliation else {
      let report = BatchOperationReconciler.reconcile(
        record: record,
        liveProfile: liveProfile,
        liveTorrentsByID: nil,
        inventoryCapturedAt: nil,
        now: nowBefore
      )
      return (report, .nothingPending)
    }
    guard let liveProfile, record.matchesServerBinding(liveProfile) else {
      let rawReport = BatchOperationReconciler.reconcile(
        record: record,
        liveProfile: liveProfile,
        liveTorrentsByID: nil,
        inventoryCapturedAt: nil,
        now: nowBefore
      )
      let persisted = persistReconciliationReport(rawReport, originalRecord: record, now: nowBefore)
      if rawReport.hasChanges && !persisted.hasChanges {
        let detail =
          batchHistoryLastError ?? L10n.string("Could not persist operation history.")
        return (persisted, .persistenceFailed(detail: detail))
      }
      return (persisted, .serverChanged)
    }
    guard record.serverID == selectedProfile.id else {
      return (
        unavailableReconciliationReport(for: record),
        .serverNotSelected(serverName: resolveLiveServerDisplayName(for: record.serverID))
      )
    }
    guard connectionState.isConnected else {
      return (
        unavailableReconciliationReport(for: record),
        .serverDisconnected(serverName: resolveLiveServerDisplayName(for: record.serverID))
      )
    }
    switch record.kind {
    case .reannounce, .moveData, .trackerEdit:
      return (unavailableReconciliationReport(for: record), .manualVerificationRequired)
    case .pause, .resume, .verify, .removal, .importTorrent, .labelChange:
      break
    }

    var seen = Set<TorrentID>()
    let targetIDs = record.items.compactMap { item -> TorrentID? in
      guard item.status.isUncertain, item.torrentID.isCanonicalInfoHash else { return nil }
      return seen.insert(item.torrentID).inserted ? item.torrentID : nil
    }
    guard !targetIDs.isEmpty else {
      return (unavailableReconciliationReport(for: record), .nonCanonicalIDs)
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
      if Self.isCancellationOrProfileChange(error) {
        return (unavailableReconciliationReport(for: record), .serverChangedDuringCheck)
      }
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return (unavailableReconciliationReport(for: record), .fetchFailed(detail: detail))
    }

    guard let currentRecord = batchOperationRecords.first(where: { $0.id == recordID }) else {
      return (nil, .missingRecord)
    }
    guard !Task.isCancelled,
      epoch == connectionEpoch,
      currentRecord.serverID == selectedProfile.id
    else {
      return (unavailableReconciliationReport(for: currentRecord), .serverChangedDuringCheck)
    }
    let currentProfile = profilesByID[currentRecord.serverID].flatMap {
      resolvedFleetServerBinding(for: $0)?.effectiveProfile
    }
    let grouped = Dictionary(grouping: fetched, by: \.id)
    // Fail closed if the daemon returned duplicate entries for any queried canonical hash so a
    // removal can never be falsely confirmed by dropping ambiguous matches.
    let hasDuplicateMatches = grouped.values.contains { $0.count > 1 }
    if hasDuplicateMatches {
      return (unavailableReconciliationReport(for: currentRecord), .ambiguousResponse)
    }
    if currentRecord.kind == .labelChange,
      grouped.values.contains(where: { $0.first?.hasLabelsEvidence == false })
    {
      return (unavailableReconciliationReport(for: currentRecord), .missingLabelsEvidence)
    }
    var uniqueByID: [TorrentID: Torrent] = [:]
    uniqueByID.reserveCapacity(grouped.count)
    for (id, matches) in grouped {
      if let only = matches.first {
        uniqueByID[id] = only
      }
    }

    let nowAfter = nowProvider()
    let rawReport = BatchOperationReconciler.reconcile(
      record: currentRecord,
      liveProfile: currentProfile,
      liveTorrentsByID: uniqueByID,
      inventoryCapturedAt: nil,
      now: nowAfter
    )
    let report = persistReconciliationReport(
      rawReport,
      originalRecord: currentRecord,
      now: nowAfter
    )
    if rawReport.hasChanges && !report.hasChanges {
      let detail = batchHistoryLastError ?? L10n.string("Could not persist operation history.")
      return (report, .persistenceFailed(detail: detail))
    }
    if report.itemResults.contains(where: { $0.outcome == .serverChanged }) {
      return (report, .serverChanged)
    }
    let confirmed = report.itemResults.filter { $0.outcome == .confirmedByLiveState }.count
    let failed = report.itemResults.filter { $0.outcome == .notApplied }.count
    let remaining = report.itemResults.filter { $0.proposedStatus.isUncertain }.count
    let manualOnly =
      remaining > 0
      && report.itemResults
        .filter { $0.proposedStatus.isUncertain }
        .allSatisfy { $0.outcome == .requiresManualVerification }
    return (
      report,
      .evaluated(confirmed: confirmed, failed: failed, remaining: remaining, manualOnly: manualOnly)
    )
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

  /// Reconciles every pending record via fresh profile-bound reads without replaying actions.
  @discardableResult
  func reconcileAllPendingBatchRecordsLive() async -> Int {
    guard !isReconcilingAllBatchRecords, reconcilingBatchRecordIDs.isEmpty else {
      return 0
    }
    let targetIDs = batchOperationRecords.filter(\.needsReconciliation).map(\.id)
    guard !targetIDs.isEmpty else {
      return 0
    }
    isReconcilingAllBatchRecords = true
    defer { isReconcilingAllBatchRecords = false }

    batchHistoryReconciliationNotice = nil
    let startingEpoch = connectionEpoch
    var updatedCount = 0
    var resolvedCount = 0
    var needsAttentionCount = 0
    var unselectedServers = Set<String>()
    var unselectedCount = 0
    var disconnectedServers = Set<String>()
    var disconnectedCount = 0
    var serverChangedCount = 0
    var persistenceFailedCount = 0
    var lastPersistenceError: String?
    var stoppedForServerChange = false

    for id in targetIDs {
      if Task.isCancelled || connectionEpoch != startingEpoch {
        stoppedForServerChange = true
        break
      }
      let result = await reconcileBatchRecordLiveInternal(id)
      if let report = result.report, report.hasChanges {
        updatedCount += 1
      }
      switch result.feedback {
      case .missingRecord, .nothingPending:
        break
      case .serverNotSelected(let serverName):
        unselectedServers.insert(serverName)
        unselectedCount += 1
        needsAttentionCount += 1
      case .serverDisconnected(let serverName):
        disconnectedServers.insert(serverName)
        disconnectedCount += 1
        needsAttentionCount += 1
      case .serverChanged:
        serverChangedCount += 1
        needsAttentionCount += 1
      case .serverChangedDuringCheck:
        stoppedForServerChange = true
        needsAttentionCount += 1
      case .persistenceFailed(let detail):
        persistenceFailedCount += 1
        lastPersistenceError = detail
        needsAttentionCount += 1
      case .manualVerificationRequired, .nonCanonicalIDs, .fetchFailed,
        .ambiguousResponse, .missingLabelsEvidence:
        needsAttentionCount += 1
      case .evaluated(let confirmed, let failed, let remaining, _):
        if confirmed > 0 || failed > 0 {
          resolvedCount += 1
        }
        if remaining > 0 {
          needsAttentionCount += 1
        }
      }
      if stoppedForServerChange {
        break
      }
    }

    if persistenceFailedCount > 0 {
      let message: String
      if resolvedCount > 0 {
        message = L10n.format(
          "Reconciled %lld record(s), but could not save %lld.",
          resolvedCount,
          persistenceFailedCount
        )
      } else {
        let detail = lastPersistenceError ?? L10n.string("Could not persist operation history.")
        message = L10n.format("Could not persist operation history: %@", detail)
      }
      setBatchHistoryReconciliationNotice(message, style: .warning)
    } else if stoppedForServerChange {
      let message =
        resolvedCount > 0
        ? L10n.format(
          "Reconciled %lld record(s); stopped because the server changed.",
          resolvedCount
        )
        : L10n.string("Server changed during reconciliation; no outcomes were updated.")
      setBatchHistoryReconciliationNotice(message, style: .warning)
    } else if resolvedCount > 0 && needsAttentionCount == 0 {
      setBatchHistoryReconciliationNotice(
        L10n.format("Reconciled %lld record(s).", resolvedCount),
        style: .success
      )
    } else if resolvedCount > 0 {
      let message: String
      if unselectedCount == needsAttentionCount && unselectedCount > 0 {
        message = L10n.format(
          "Reconciled %lld record(s); select the other server and connect for %lld.",
          resolvedCount,
          unselectedCount
        )
      } else if disconnectedCount == needsAttentionCount && disconnectedCount > 0 {
        message = L10n.format(
          "Reconciled %lld record(s); connect to verify %lld remaining.",
          resolvedCount,
          disconnectedCount
        )
      } else {
        message = L10n.format(
          "Reconciled %lld record(s); %lld still need attention.",
          resolvedCount,
          needsAttentionCount
        )
      }
      setBatchHistoryReconciliationNotice(message, style: .warning)
    } else if unselectedCount > 0 && unselectedCount == needsAttentionCount {
      if unselectedServers.count == 1, let onlyName = unselectedServers.first {
        let message =
          unselectedCount == 1
          ? L10n.format("Select %@ and connect to reconcile this record.", onlyName)
          : L10n.format(
            "Select %@ and connect to reconcile %lld records.",
            onlyName,
            unselectedCount
          )
        setBatchHistoryReconciliationNotice(message, style: .warning)
      } else {
        setBatchHistoryReconciliationNotice(
          L10n.format(
            "Select the affected server and connect to reconcile %lld record(s).",
            unselectedCount
          ),
          style: .warning
        )
      }
    } else if disconnectedCount > 0 && disconnectedCount == needsAttentionCount {
      if disconnectedServers.count == 1, let onlyName = disconnectedServers.first {
        let message =
          disconnectedCount == 1
          ? L10n.format("Connect to %@ to reconcile this record.", onlyName)
          : L10n.format(
            "Connect to %@ to reconcile %lld records.",
            onlyName,
            disconnectedCount
          )
        setBatchHistoryReconciliationNotice(message, style: .warning)
      } else {
        setBatchHistoryReconciliationNotice(
          L10n.format(
            "Connect to the server to reconcile %lld record(s).",
            disconnectedCount
          ),
          style: .warning
        )
      }
    } else if serverChangedCount > 0 && serverChangedCount == needsAttentionCount {
      setBatchHistoryReconciliationNotice(
        L10n.string("Server profile changed or was removed; outcomes cannot be verified."),
        style: .warning
      )
    } else if needsAttentionCount > 0 {
      setBatchHistoryReconciliationNotice(
        L10n.string("No outcomes could be verified from live server state."),
        style: .warning
      )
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

  /// Re-resolve the endpoint and credentials used for the history token at each undo check.
  private func verifiedLabelUndoProfile(for record: BatchOperationRecord) -> ServerProfile? {
    guard record.serverID == selectedProfile.id,
      let profile = profilesByID[record.serverID],
      let effectiveProfile = resolvedFleetServerBinding(for: profile)?.effectiveProfile,
      record.matchesServerBinding(effectiveProfile)
    else { return nil }
    return effectiveProfile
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
    guard epoch == connectionEpoch, verifiedLabelUndoProfile(for: originalRecord) != nil else {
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
      let currentProfile = verifiedLabelUndoProfile(for: currentRecord),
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
    var partialUpdatesByID: [TorrentID: (expected: [String], remaining: [String])] = [:]
    var partialCount = 0
    var partialRemovedTags = Set<String>()
    var partialFailedAddTags = Set<String>()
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
        verifiedLabelUndoProfile(for: activeRecord) != nil,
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
          let latestProfile = verifiedLabelUndoProfile(for: latestRecord),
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
        let removedTagSet = Set(writeResult.removedTags)
        for entry in verifiedEntries {
          if let skipCategory = writeResult.skippedByID[entry.torrentID] {
            hadFailure = true
            undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
              status: .skipped,
              failureCategory: skipCategory
            )
            continue
          }
          if let incompleteCategory = writeResult.incompleteByID[entry.torrentID] {
            hadFailure = true
            if writeResult.removedTagsBeforeFailure {
              partialCount += 1
              partialRemovedTags.formUnion(writeResult.removedTags)
              partialFailedAddTags.formUnion(writeResult.failedAddTags)
              let remaining = entry.expectedCurrentLabels.filter {
                !removedTagSet.contains($0)
              }
              partialUpdatesByID[entry.torrentID] = (
                expected: entry.expectedCurrentLabels,
                remaining: remaining
              )
              undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
                status: .unknown,
                failureCategory: incompleteCategory
              )
            } else {
              let status: BatchOutcomeStatus =
                incompleteCategory.isUncertainAfterDispatch ? .unknown : .failed
              undoUpdates[entry.undoItem.id] = BatchOperationItemUpdate(
                status: status,
                failureCategory: incompleteCategory
              )
            }
            if incompleteCategory == .cancelled || incompleteCategory == .profileChanged {
              stoppedEarly = true
            }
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

    let undoPersisted = updateBatchItems(recordID: undoRecord.id, updates: undoUpdates)
    let originalPersisted: Bool
    if originalUpdates.isEmpty {
      originalPersisted = true
    } else if undoPersisted {
      // Preserve the original record's confirmed status if only its undone marker fails to save.
      originalPersisted = updateBatchItems(
        recordID: originalRecord.id,
        updates: originalUpdates,
        markUnknownOnFailure: false
      )
    } else {
      // Keep the unsaved undo outcome and error visible instead of overwriting with a reload.
      originalPersisted = false
    }
    let persistenceFailed = !undoPersisted || !originalPersisted

    if epoch == connectionEpoch && (!stagedLabelsByID.isEmpty || !partialUpdatesByID.isEmpty) {
      var optimisticByID: [TorrentID: Torrent] = [:]
      for (id, labels) in stagedLabelsByID {
        if let live = torrentsByID[id] {
          optimisticByID[id] = live.updatingOptimisticFields(labels: labels)
        }
      }
      for (id, partial) in partialUpdatesByID {
        if let live = torrentsByID[id],
          TorrentLabelUtility.normalizeList(live.labels)
            == TorrentLabelUtility.normalizeList(partial.expected)
        {
          optimisticByID[id] = live.updatingOptimisticFields(labels: partial.remaining)
        }
      }
      if !optimisticByID.isEmpty {
        applyOptimisticTorrentUpdates(optimisticByID)
      }
      refreshGeneration += 1
    }

    if !hadFailure && !stoppedEarly && !persistenceFailed && epoch == connectionEpoch
      && !stagedLabelsByID.isEmpty
    {
      showNotice(
        L10n.format("Reverted labels on %lld torrent(s)", stagedLabelsByID.count),
        style: .success
      )
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false)
      }
      return true
    } else if persistenceFailed {
      if epoch == connectionEpoch && (!stagedLabelsByID.isEmpty || partialCount > 0)
        && labelMutationWaiters.isEmpty
      {
        await refresh(forceSessionFetch: false, forceFullSync: partialCount > 0)
      }
      return false
    } else if partialCount > 0 && epoch == connectionEpoch {
      let attentionLabels = partialFailedAddTags.union(partialRemovedTags).sorted()
      let detail = SensitiveTextRedactor.redactSensitiveText(
        attentionLabels.joined(separator: ", ")
      )
      if !detail.isEmpty {
        showNotice(
          L10n.format(
            "Partially reverted labels on %lld torrent(s); check labels: %@",
            partialCount,
            detail
          ),
          style: .warning
        )
      } else {
        showNotice(
          L10n.format(
            "Partially reverted labels on %lld torrent(s); check Operation History.",
            partialCount
          ),
          style: .warning
        )
      }
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false, forceFullSync: true)
      }
      return false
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
      batchHistoryReconciliationNotice = nil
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
