import Foundation

/// Outcome of reconciling an uncertain batch operation item against live daemon state.
public enum BatchReconciliationOutcome: Equatable, Sendable {
  /// Live state matches the intended operation result.
  case confirmedByLiveState
  /// Live state shows the operation did not take effect (for example, labels match prior state).
  case notApplied
  /// Live state diverges from both prior and intended state (out-of-band edit).
  case diverged
  /// Server profile is missing or its endpoint/credentials/engine no longer match the record.
  case serverChanged
  /// Live server inventory is unavailable (disconnected or target missing).
  case unavailable
  /// Operation arguments are intentionally redacted from disk, so manual verification is needed.
  case requiresManualVerification
}

/// Per-item reconciliation result produced by `BatchOperationReconciler.reconcile`.
public struct BatchReconciliationItemResult: Equatable, Identifiable, Sendable {
  /// Item identifier within the batch record.
  public let id: UUID
  /// Torrent identifier associated with the item.
  public let torrentID: TorrentID
  /// Item status before reconciliation.
  public let previousStatus: BatchOutcomeStatus
  /// Item status proposed by reconciliation.
  public let proposedStatus: BatchOutcomeStatus
  /// Failure or uncertainty category proposed by reconciliation.
  public let proposedFailureCategory: BatchFailureCategory?
  /// Classification describing how the live state compared to the record.
  public let outcome: BatchReconciliationOutcome

  /// Creates a reconciliation item result.
  public init(
    id: UUID,
    torrentID: TorrentID,
    previousStatus: BatchOutcomeStatus,
    proposedStatus: BatchOutcomeStatus,
    proposedFailureCategory: BatchFailureCategory?,
    outcome: BatchReconciliationOutcome
  ) {
    self.id = id
    self.torrentID = torrentID
    self.previousStatus = previousStatus
    self.proposedStatus = proposedStatus
    self.proposedFailureCategory = proposedFailureCategory
    self.outcome = outcome
  }
}

/// Summary report returned after reconciling a batch operation record against live state.
public struct BatchReconciliationReport: Equatable, Sendable {
  /// Record identifier evaluated.
  public let recordID: UUID
  /// Updated record with any reconciled status transitions applied.
  public let updatedRecord: BatchOperationRecord
  /// Per-item reconciliation details for every item evaluated.
  public let itemResults: [BatchReconciliationItemResult]
  /// True when at least one item's status or reconciliation metadata changed.
  public let hasChanges: Bool
  /// True when retry is safe to offer for explicitly failed items on the verified server binding.
  public let canOfferRetry: Bool

  /// Creates a reconciliation report.
  public init(
    recordID: UUID,
    updatedRecord: BatchOperationRecord,
    itemResults: [BatchReconciliationItemResult],
    hasChanges: Bool,
    canOfferRetry: Bool
  ) {
    self.recordID = recordID
    self.updatedRecord = updatedRecord
    self.itemResults = itemResults
    self.hasChanges = hasChanges
    self.canOfferRetry = canOfferRetry
  }
}

/// Eligibility verdict indicating whether failed items in a record may be offered for retry.
public enum BatchRetryEligibility: Equatable, Sendable {
  /// Explicitly failed items verified against the original server binding may be retried.
  case allowed(torrentIDs: [TorrentID])
  /// Retry is blocked until pending/unknown outcomes are reconciled against live state.
  case blockedReconciliationRequired
  /// Retry is blocked because the server profile is missing or repointed.
  case blockedServerChanged
  /// Retry is blocked because no explicitly failed items remain.
  case blockedNoRetryableItems
}

/// Reason why a label-change item cannot be safely undone.
public enum BatchLabelUndoBlockReason: Equatable, Sendable {
  /// Record is not a label change operation.
  case notLabelChange
  /// Item outcome is not confirmed.
  case notConfirmed
  /// Verified undo has already been applied to this item.
  case alreadyUndone
  /// Safe prior/target label snapshot is unavailable (for example, omitted due to redaction).
  case missingSafeLabelSnapshot
  /// Item lacks a canonical SHA-1/SHA-256 infohash identity.
  case nonCanonicalTorrentIdentity
  /// Target server profile no longer exists.
  case serverMissing
  /// Target server engine, endpoint, or credentials changed since the edit.
  case serverIdentityChanged
  /// Live server does not currently support label edits.
  case engineUnsupported
  /// Live torrent inventory is not currently connected.
  case inventoryUnavailable
  /// Target torrent is no longer present on the server.
  case torrentMissing
  /// Live torrent identity key no longer matches the recorded identity.
  case torrentIdentityChanged
  /// Live labels no longer match the recorded post-edit target labels.
  case stateDiverged(currentLabels: [String], expectedLabels: [String])

  /// Localized human-readable explanation of why undo is blocked.
  public var localizedDescription: String {
    switch self {
    case .notLabelChange:
      return L10n.string("Only label edits can be undone.")
    case .notConfirmed:
      return L10n.string("Only confirmed label edits can be undone.")
    case .alreadyUndone:
      return L10n.string("This label change was already undone.")
    case .missingSafeLabelSnapshot:
      return L10n.string("Prior label values were not stored for safety.")
    case .nonCanonicalTorrentIdentity:
      return L10n.string("Torrent lacks a canonical infohash identity.")
    case .serverMissing:
      return L10n.string("Original server profile is no longer available.")
    case .serverIdentityChanged:
      return L10n.string("Server endpoint or credentials changed since this edit.")
    case .engineUnsupported:
      return L10n.string("Current server does not support label changes.")
    case .inventoryUnavailable:
      return L10n.string("Connect to the server to verify current labels before undo.")
    case .torrentMissing:
      return L10n.string("Torrent is no longer present on this server.")
    case .torrentIdentityChanged:
      return L10n.string("Torrent identity changed since this edit.")
    case .stateDiverged:
      return L10n.string("Labels were edited out of band and no longer match the recorded result.")
    }
  }
}

/// Per-item reversal preview for a P1 verified label undo.
public struct BatchLabelUndoItemPreview: Equatable, Identifiable, Sendable {
  /// Original `BatchOperationItem` identifier.
  public let id: UUID
  /// Canonical torrent identifier.
  public let torrentID: TorrentID
  /// Current live normalized labels on the server, if loaded.
  public let currentLabels: [String]
  /// Normalized labels that would be restored if undone.
  public let revertToLabels: [String]
  /// Non-nil when undo is blocked for this item.
  public let blockReason: BatchLabelUndoBlockReason?

  /// True when every safety check passed and this item can be reverted.
  public var isEligible: Bool { blockReason == nil }

  /// Creates an item undo preview.
  public init(
    id: UUID,
    torrentID: TorrentID,
    currentLabels: [String],
    revertToLabels: [String],
    blockReason: BatchLabelUndoBlockReason?
  ) {
    self.id = id
    self.torrentID = torrentID
    self.currentLabels = currentLabels
    self.revertToLabels = revertToLabels
    self.blockReason = blockReason
  }
}

/// Preview of a verified P1 label-change reversal bound to the original server identity.
public struct BatchLabelUndoPreview: Equatable, Identifiable, Sendable {
  /// Matches `recordID`.
  public var id: UUID { recordID }
  /// Original batch operation record identifier.
  public let recordID: UUID
  /// Target server profile identifier.
  public let serverID: UUID
  /// Target server engine kind.
  public let serverEngine: EngineKind
  /// SHA-256 connection token verified against the live server profile.
  public let serverConnectionToken: String
  /// Original edit timestamp.
  public let createdAt: Date
  /// Per-item eligibility and before/after reversal preview.
  public let items: [BatchLabelUndoItemPreview]

  /// Items that passed all identity and state checks and can be safely reverted.
  public var eligibleItems: [BatchLabelUndoItemPreview] {
    items.filter(\.isEligible)
  }

  /// Items blocked from undo with explicit reasons.
  public var blockedItems: [BatchLabelUndoItemPreview] {
    items.filter { !$0.isEligible }
  }

  /// True when at least one item is eligible for verified reversal.
  public var canApplyEligible: Bool {
    !eligibleItems.isEmpty
  }

  /// True when every item in the record is eligible for reversal.
  public var canApplyAll: Bool {
    !items.isEmpty && blockedItems.isEmpty
  }

  /// Creates a label undo preview.
  public init(
    recordID: UUID,
    serverID: UUID,
    serverEngine: EngineKind,
    serverConnectionToken: String,
    createdAt: Date,
    items: [BatchLabelUndoItemPreview]
  ) {
    self.recordID = recordID
    self.serverID = serverID
    self.serverEngine = serverEngine
    self.serverConnectionToken = serverConnectionToken
    self.createdAt = createdAt
    self.items = items
  }
}

/// Pure reconciliation, retry-gating, and P1 label-undo eligibility engine.
public enum BatchOperationReconciler: Sendable {
  /// Reconciles uncertain items in `record` against live server profile and inventory state.
  ///
  /// When `inventoryCapturedAt` is non-nil, cached snapshots not strictly newer than an uncertain
  /// item's operation timestamp are treated as unavailable so stale caches cannot persist terminal
  /// outcomes. Pass `nil` only for snapshots fetched directly from the daemon after the operation.
  public static func reconcile(
    record: BatchOperationRecord,
    liveProfile: ServerProfile?,
    liveTorrentsByID: [TorrentID: Torrent]?,
    inventoryCapturedAt: Date? = nil,
    now: Date = Date()
  ) -> BatchReconciliationReport {
    var updated = record
    var results: [BatchReconciliationItemResult] = []
    var hasChanges = false

    let serverMatches = liveProfile.map { record.matchesServerBinding($0) } ?? false

    for index in updated.items.indices {
      var item = updated.items[index]
      guard item.status.isUncertain else {
        continue
      }

      let outcome: BatchReconciliationOutcome
      let proposedStatus: BatchOutcomeStatus
      let proposedFailure: BatchFailureCategory?

      if !serverMatches {
        outcome = .serverChanged
        proposedStatus = .unknown
        proposedFailure = .profileChanged
      } else if let liveTorrentsByID,
        Self.inventoryCoversItem(
          item: item,
          record: record,
          inventoryCapturedAt: inventoryCapturedAt
        )
      {
        let evaluated = evaluateLiveItem(
          item: item,
          kind: record.kind,
          liveTorrentsByID: liveTorrentsByID
        )
        outcome = evaluated.outcome
        proposedStatus = evaluated.status
        proposedFailure = evaluated.failure
      } else {
        // Leave item metadata untouched when no post-operation inventory snapshot is available so
        // later syncs captured after the operation are not masked by a premature reconcile click.
        results.append(
          BatchReconciliationItemResult(
            id: item.id,
            torrentID: item.torrentID,
            previousStatus: item.status,
            proposedStatus: item.status,
            proposedFailureCategory: item.failureCategory,
            outcome: .unavailable
          )
        )
        continue
      }

      if item.status != proposedStatus || item.failureCategory != proposedFailure
        || (outcome != .unavailable && item.reconciledAt == nil)
      {
        let previousStatus = item.status
        item.status = proposedStatus
        item.failureCategory = proposedFailure
        item.reconciledAt = now
        item.updatedAt = now
        updated.items[index] = item
        hasChanges = true
        results.append(
          BatchReconciliationItemResult(
            id: item.id,
            torrentID: item.torrentID,
            previousStatus: previousStatus,
            proposedStatus: proposedStatus,
            proposedFailureCategory: proposedFailure,
            outcome: outcome
          )
        )
      } else {
        results.append(
          BatchReconciliationItemResult(
            id: item.id,
            torrentID: item.torrentID,
            previousStatus: item.status,
            proposedStatus: proposedStatus,
            proposedFailureCategory: proposedFailure,
            outcome: outcome
          )
        )
      }
    }

    if hasChanges {
      updated.updatedAt = now
    }

    let retry = retryEligibility(for: updated, liveProfile: liveProfile)
    let canOfferRetry: Bool
    if case .allowed = retry {
      canOfferRetry = true
    } else {
      canOfferRetry = false
    }

    return BatchReconciliationReport(
      recordID: record.id,
      updatedRecord: updated,
      itemResults: results,
      hasChanges: hasChanges,
      canOfferRetry: canOfferRetry
    )
  }

  /// Determines whether failed items in `record` may be offered for retry on `liveProfile`.
  public static func retryEligibility(
    for record: BatchOperationRecord,
    liveProfile: ServerProfile?
  ) -> BatchRetryEligibility {
    guard let liveProfile, record.matchesServerBinding(liveProfile) else {
      return .blockedServerChanged
    }
    if record.needsReconciliation {
      return .blockedReconciliationRequired
    }
    let failedIDs = record.items.filter { $0.status == .failed }.map(\.torrentID)
    guard !failedIDs.isEmpty else {
      return .blockedNoRetryableItems
    }
    return .allowed(torrentIDs: failedIDs)
  }

  /// Builds a verified P1 reversal preview for a confirmed label change record.
  public static func buildLabelUndoPreview(
    for record: BatchOperationRecord,
    liveProfile: ServerProfile?,
    liveTorrentsByID: [TorrentID: Torrent]?,
    labelsSupported: Bool = true
  ) -> BatchLabelUndoPreview {
    let itemPreviews: [BatchLabelUndoItemPreview] = record.items.map { item in
      let revertLabels = item.labelDelta?.priorLabels ?? []
      let currentLabels =
        liveTorrentsByID?[item.torrentID].flatMap { torrent in
          torrent.hasLabelsEvidence ? TorrentLabelUtility.normalizeList(torrent.labels) : nil
        }
        ?? []
      let reason = labelUndoBlockReason(
        record: record,
        item: item,
        liveProfile: liveProfile,
        liveTorrentsByID: liveTorrentsByID,
        labelsSupported: labelsSupported
      )
      return BatchLabelUndoItemPreview(
        id: item.id,
        torrentID: item.torrentID,
        currentLabels: currentLabels,
        revertToLabels: revertLabels,
        blockReason: reason
      )
    }

    return BatchLabelUndoPreview(
      recordID: record.id,
      serverID: record.serverID,
      serverEngine: record.serverEngine,
      serverConnectionToken: record.serverConnectionToken,
      createdAt: record.createdAt,
      items: itemPreviews
    )
  }

  private static func inventoryCoversItem(
    item: BatchOperationItem,
    record: BatchOperationRecord,
    inventoryCapturedAt: Date?
  ) -> Bool {
    guard let inventoryCapturedAt else {
      return true
    }
    let requiredTimestamp = max(record.createdAt, item.updatedAt)
    return inventoryCapturedAt > requiredTimestamp
  }

  private static func labelUndoBlockReason(
    record: BatchOperationRecord,
    item: BatchOperationItem,
    liveProfile: ServerProfile?,
    liveTorrentsByID: [TorrentID: Torrent]?,
    labelsSupported: Bool
  ) -> BatchLabelUndoBlockReason? {
    guard record.kind == .labelChange else {
      return .notLabelChange
    }
    guard item.status == .confirmed else {
      return .notConfirmed
    }
    guard !item.isUndone else {
      return .alreadyUndone
    }
    guard let delta = item.labelDelta, delta.isSanitizedForStorage, !delta.isNoOp else {
      return .missingSafeLabelSnapshot
    }
    guard item.torrentID.isCanonicalInfoHash else {
      return .nonCanonicalTorrentIdentity
    }
    guard let liveProfile else {
      return .serverMissing
    }
    guard record.matchesServerBinding(liveProfile) else {
      return .serverIdentityChanged
    }
    guard labelsSupported else {
      return .engineUnsupported
    }
    guard let liveTorrentsByID else {
      return .inventoryUnavailable
    }
    guard let liveTorrent = liveTorrentsByID[item.torrentID] else {
      return .torrentMissing
    }
    guard liveTorrent.stableIdentityKey == item.torrentIdentityKey else {
      return .torrentIdentityChanged
    }
    guard liveTorrent.hasLabelsEvidence else {
      return .inventoryUnavailable
    }
    let current = TorrentLabelUtility.normalizeList(liveTorrent.labels)
    let expected = TorrentLabelUtility.normalizeList(delta.targetLabels)
    guard current == expected else {
      return .stateDiverged(currentLabels: current, expectedLabels: expected)
    }
    return nil
  }

  private static func evaluateLiveItem(
    item: BatchOperationItem,
    kind: BatchOperationKind,
    liveTorrentsByID: [TorrentID: Torrent]
  ) -> (
    outcome: BatchReconciliationOutcome,
    status: BatchOutcomeStatus,
    failure: BatchFailureCategory?
  ) {
    switch kind {
    case .labelChange:
      guard let delta = item.labelDelta, delta.isSanitizedForStorage else {
        return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)
      }
      guard let live = liveTorrentsByID[item.torrentID],
        live.stableIdentityKey == item.torrentIdentityKey
      else {
        return (.unavailable, .unknown, .missingItem)
      }
      guard live.hasLabelsEvidence else {
        return (.unavailable, item.status, item.failureCategory)
      }
      let current = TorrentLabelUtility.normalizeList(live.labels)
      let target = TorrentLabelUtility.normalizeList(delta.targetLabels)
      let prior = TorrentLabelUtility.normalizeList(delta.priorLabels)
      if current == target {
        return (.confirmedByLiveState, .confirmed, nil)
      }
      if current == prior {
        return (.notApplied, .failed, item.failureCategory ?? .unknown)
      }
      return (.diverged, .unknown, .unknown)

    case .removal:
      if item.torrentID.isCanonicalInfoHash {
        if let live = liveTorrentsByID[item.torrentID],
          live.stableIdentityKey == item.torrentIdentityKey
        {
          return (.notApplied, .failed, item.failureCategory ?? .unknown)
        }
        return (.confirmedByLiveState, .confirmed, nil)
      }
      return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)

    case .importTorrent:
      if item.torrentID.isCanonicalInfoHash {
        if let live = liveTorrentsByID[item.torrentID],
          live.stableIdentityKey == item.torrentIdentityKey
        {
          return (.confirmedByLiveState, .confirmed, nil)
        }
        return (.notApplied, .failed, item.failureCategory ?? .unknown)
      }
      return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)

    case .pause:
      guard item.torrentID.isCanonicalInfoHash else {
        return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)
      }
      guard let live = liveTorrentsByID[item.torrentID],
        live.stableIdentityKey == item.torrentIdentityKey
      else {
        return (.unavailable, .unknown, .missingItem)
      }
      guard live.telemetry.status else {
        return (.unavailable, item.status, item.failureCategory)
      }
      if live.status.isPaused {
        return (.confirmedByLiveState, .confirmed, nil)
      }
      return (.notApplied, .failed, item.failureCategory ?? .unknown)

    case .resume:
      guard item.torrentID.isCanonicalInfoHash else {
        return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)
      }
      guard let live = liveTorrentsByID[item.torrentID],
        live.stableIdentityKey == item.torrentIdentityKey
      else {
        return (.unavailable, .unknown, .missingItem)
      }
      guard live.telemetry.status else {
        return (.unavailable, item.status, item.failureCategory)
      }
      if !live.status.isPaused {
        return (.confirmedByLiveState, .confirmed, nil)
      }
      return (.notApplied, .failed, item.failureCategory ?? .unknown)

    case .verify:
      guard item.torrentID.isCanonicalInfoHash else {
        return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)
      }
      guard let live = liveTorrentsByID[item.torrentID],
        live.stableIdentityKey == item.torrentIdentityKey
      else {
        return (.unavailable, .unknown, .missingItem)
      }
      guard live.telemetry.status else {
        return (.unavailable, item.status, item.failureCategory)
      }
      if live.status == .check || live.status == .checkWait {
        return (.confirmedByLiveState, .confirmed, nil)
      }
      return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)

    case .reannounce, .moveData, .trackerEdit:
      // Transient reannounce events, raw destination paths, and tracker URLs are not retained.
      return (.requiresManualVerification, .unknown, item.failureCategory ?? .unknown)
    }
  }
}
