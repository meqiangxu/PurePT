import Foundation

/// Mobile purchase entitlement tier used solely to verify safeguard invariance across tiers.
public enum MobilePurchaseState: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
  /// Free single-server tier.
  case free
  /// Active one-time Mobile Pro unlock.
  case pro
  /// Previously unlocked Mobile Pro entitlement that was refunded or revoked.
  case revokedPro

  /// True when Mobile Pro features (multi-server switching and combined view) are unlocked.
  public var hasProAccess: Bool {
    self == .pro
  }

  /// True when a previous Mobile Pro unlock has been refunded or revoked.
  public var isRevoked: Bool {
    self == .revokedPro
  }

  /// Localized display label for the current entitlement tier.
  public var displayLabel: String {
    switch self {
    case .free:
      return L10n.string("Free")
    case .pro:
      return L10n.string("Pro")
    case .revokedPro:
      return L10n.string("Pro (Revoked)")
    }
  }
}

/// Entry point invoking a safety preflight check or confirmed action.
public enum SafetyEntryPoint: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
  /// In-app manual `.torrent` or `magnet:` import.
  case manualImport
  /// Share Extension import preview and submission.
  case shareImport
  /// Single-task pause, resume, or remove action.
  case singleTaskAction
  /// Multi-task batch pause, resume, or remove action.
  case batchAction
}

/// Transfer control action guarded by PT Safe Mode, H&R rules, and removal safety checks.
public enum ProtectedTransferAction: Equatable, Hashable, Sendable {
  /// Pause one or more transfers.
  case pause
  /// Resume one or more transfers.
  case resume
  /// Remove one or more transfers, optionally deleting remote payload data.
  case remove(deleteLocalData: Bool)
}

/// Specific restriction attached to a transfer during preflight or confirmation re-evaluation.
public enum TransferSafetyRestriction: Equatable, Hashable, Sendable {
  /// Pausing would interrupt an active H&R-protected transfer.
  case hitAndRunProtected(HitAndRunEvaluation)
  /// Removing could incur an H&R penalty on a protected or downloaded incomplete transfer.
  case hitAndRunRemovalWarning(HitAndRunEvaluation)
  /// A specific sibling would lose data it still needs to seed.
  case siblingRemovalWarning(TorrentID, HitAndRunEvaluation)
  /// Deleting remote data overlaps with one or more sibling torrents.
  case crossSeedCollision(siblingNames: [String], collisionCount: Int)
  /// File-list collision verification could not finish completely (fail-closed).
  case incompleteCollisionCheck(message: String)
  /// PT Safe Mode is not verified disabled on the daemon for an active start/resume.
  case ptSafeModeNotVerified(PTSafeModeAssessment)
  /// The server did not provide the inventory needed to evaluate this task.
  case inventoryUnavailable
  /// Target task is no longer present on the remote server.
  case taskMissing
}

/// Per-task eligibility disposition returned by `MobileSafetyGuard`.
public enum TransferSafetyDisposition: Equatable, Hashable, Sendable {
  /// Safe to execute without additional restriction warnings.
  case eligible
  /// Allowed only after explicit user confirmation of the explained restrictions.
  case restricted
  /// Must not execute (for example PT Safe Mode unverified on resume or missing task).
  case blocked
  /// Already in the requested end state (for example already paused).
  case alreadySatisfied
}

/// Normalized fingerprint key identifying a transfer restriction kind and severity.
public enum TransferRestrictionKind: Equatable, Hashable, Sendable {
  /// Active H&R-protected transfer pause restriction.
  case hitAndRunProtected(matchedTrackerHost: String?, requiresRemovalWarning: Bool)
  /// H&R removal warning restriction.
  case hitAndRunRemovalWarning(matchedTrackerHost: String?, requiresRemovalWarning: Bool)
  /// An affected sibling and its rule, independent of changing countdown values.
  case siblingRemovalWarning(TorrentID, String?, HitAndRunRule?)
  /// Cross-seed payload collision with the specified sibling count.
  case crossSeedCollision(collisionCount: Int)
  /// Incomplete cross-seed collision verification (fail-closed).
  case incompleteCollisionCheck
  /// PT Safe Mode could not be verified disabled.
  case ptSafeModeNotVerified
  /// Inventory could not be read.
  case inventoryUnavailable
  /// Target task is missing from the server.
  case taskMissing
}

extension TransferSafetyRestriction {
  /// Normalized confirmation fingerprint key capturing restriction kind and severity.
  public var fingerprintKey: TransferRestrictionKind {
    switch self {
    case .hitAndRunProtected(let eval):
      return .hitAndRunProtected(
        matchedTrackerHost: eval.matchedTrackerHost,
        requiresRemovalWarning: eval.requiresRemovalWarning
      )
    case .hitAndRunRemovalWarning(let eval):
      return .hitAndRunRemovalWarning(
        matchedTrackerHost: eval.matchedTrackerHost,
        requiresRemovalWarning: eval.requiresRemovalWarning
      )
    case .siblingRemovalWarning(let id, let evaluation):
      return .siblingRemovalWarning(id, evaluation.matchedTrackerHost, evaluation.appliedRule)
    case .crossSeedCollision(_, let collisionCount):
      return .crossSeedCollision(collisionCount: collisionCount)
    case .incompleteCollisionCheck:
      return .incompleteCollisionCheck
    case .ptSafeModeNotVerified:
      return .ptSafeModeNotVerified
    case .inventoryUnavailable:
      return .inventoryUnavailable
    case .taskMissing:
      return .taskMissing
    }
  }
}

/// Per-task safety evaluation item surfaced in confirmation UI and audit assertions.
public struct TransferSafetyItem: Identifiable, Equatable, Sendable {
  /// Canonical identifier of the evaluated transfer.
  public let id: TorrentID
  /// Passkey-redacted display name of the transfer.
  public let redactedName: String
  /// Normalized primary tracker host, if available.
  public let primaryTrackerHost: String?
  /// Eligibility disposition for this transfer.
  public let disposition: TransferSafetyDisposition
  /// Detailed H&R evaluation, when applicable.
  public let hitAndRunEvaluation: HitAndRunEvaluation?
  /// All active restrictions explaining why confirmation or blocking applies.
  public let restrictions: [TransferSafetyRestriction]

  // Keep the evaluated facts, including the redacted sibling names, fixed across language changes.
  fileprivate enum Notice: Equatable, Sendable {
    case key(String)
    case detail(String)
    case ptSafe(PTSafeModeState)
    case hitAndRun(HitAndRunEvaluation)
    case sharedPayload(Int)
    case sibling(String, HitAndRunEvaluation)

    var text: String {
      switch self {
      case .key(let key):
        return L10n.string(key)
      case .detail(let detail):
        return detail
      case .ptSafe(let state):
        return PTSafeModeAssessment.explanation(for: state)
      case .hitAndRun(let evaluation):
        return evaluation.detailedRemainingDescription
      case .sharedPayload(let count):
        return L10n.plural(
          count,
          singular: "Shares payload data with %lld other task.",
          plural: "Shares payload data with %lld other tasks."
        )
      case .sibling(let name, let evaluation):
        return L10n.string(
          "A cross-seeded sibling sharing this payload is H&R-protected. Deleting local "
            + "files would break it."
        ) + " " + name + " · " + evaluation.detailedRemainingDescription
      }
    }
  }

  private let notices: [Notice]

  /// Localized, redacted human-readable explanation for this transfer.
  public var explanation: String {
    if notices.count == 1, case .detail(let detail) = notices.first { return detail }
    return SensitiveTextRedactor.redactTrackerMessage(notices.map(\.text).joined(separator: " "))
  }

  /// Fingerprint set capturing every restriction kind and severity requiring confirmation.
  public var restrictionFingerprint: Set<TransferRestrictionKind> {
    Set(restrictions.map(\.fingerprintKey))
  }

  /// Creates a per-task safety evaluation item.
  public init(
    id: TorrentID,
    redactedName: String,
    primaryTrackerHost: String?,
    disposition: TransferSafetyDisposition,
    hitAndRunEvaluation: HitAndRunEvaluation?,
    restrictions: [TransferSafetyRestriction],
    explanation: String
  ) {
    self.init(
      id: id, redactedName: redactedName, primaryTrackerHost: primaryTrackerHost,
      disposition: disposition, hitAndRunEvaluation: hitAndRunEvaluation,
      restrictions: restrictions, notices: [.detail(explanation)])
  }

  fileprivate init(
    id: TorrentID,
    redactedName: String,
    primaryTrackerHost: String?,
    disposition: TransferSafetyDisposition,
    hitAndRunEvaluation: HitAndRunEvaluation?,
    restrictions: [TransferSafetyRestriction],
    notices: [Notice]
  ) {
    self.id = id
    self.redactedName = redactedName
    self.primaryTrackerHost = primaryTrackerHost
    self.disposition = disposition
    self.hitAndRunEvaluation = hitAndRunEvaluation
    self.restrictions = restrictions
    self.notices = notices
  }
}

/// Structural information reviewed by the user, excluding live transfer counters.
private struct ReviewedPayload: Equatable, Sendable {
  let transmissionID: Int?
  let addedDate: TimeInterval
  let directory: String
  let name: String
  let hasNameEvidence: Bool
  let paths: [String]

  init(_ torrent: Torrent, files: [TorrentFile]?) {
    transmissionID = torrent.transmissionID
    addedDate = torrent.addedDate
    directory = torrent.downloadDir
    name = torrent.name
    hasNameEvidence = torrent.telemetry.name
    paths = (files ?? torrent.files).map(\.name)
  }
}

/// Aggregate safety report covering a single-task or batch transfer action.
public struct TransferActionSafetyReport: Equatable, Sendable {
  /// Entry point requesting this safety evaluation.
  public let entryPoint: SafetyEntryPoint
  /// Action being evaluated.
  public let action: ProtectedTransferAction
  /// Target server identifier.
  public let serverID: UUID
  /// Redacted target server name.
  public let serverName: String
  /// Target daemon engine kind.
  public let engine: EngineKind
  /// PT Safe Mode assessment fetched when the action requires it (such as `.resume`).
  public let ptSafeAssessment: PTSafeModeAssessment?
  /// Per-task evaluations ordered identically to the requested target IDs.
  public let items: [TransferSafetyItem]
  /// Cross-seed collision report computed for destructive removals.
  public let collisionReport: CrossSeedCollisionReport
  /// True when collision verification failed closed due to missing/truncated/erroring data.
  public let collisionProbeDidFail: Bool
  /// Timestamp when this evaluation was performed.
  public let evaluatedAt: Date
  /// Local hardlink observations, including unavailability for unmapped remote paths.
  public let hardlinks: BatchHardlinkInspectionSummary
  fileprivate let binding: BackendProfileBinding
  fileprivate let payloads: [TorrentID: ReviewedPayload]

  /// Structural identity for each action, including the full scope for data deletion.
  struct ReviewedScope: Equatable, Sendable {
    fileprivate let payloads: [TorrentID: ReviewedPayload]
    fileprivate let hardlinks: BatchHardlinkInspectionSummary

    func matches(_ id: TorrentID, in fresh: TransferActionSafetyReport) -> Bool {
      guard let reviewed = payloads[id] else { return false }
      return fresh.payloads[id] == reviewed
    }
  }

  var reviewedScope: ReviewedScope {
    ReviewedScope(payloads: payloads, hardlinks: hardlinks)
  }

  /// Creates a blocked resume report carrying a fresh PT Safe Mode assessment.
  fileprivate func blockingResume(
    with assessment: PTSafeModeAssessment
  ) -> TransferActionSafetyReport {
    let blockedItems = items.map { item in
      TransferSafetyItem(
        id: item.id,
        redactedName: item.redactedName,
        primaryTrackerHost: item.primaryTrackerHost,
        disposition: .blocked,
        hitAndRunEvaluation: item.hitAndRunEvaluation,
        restrictions: [.ptSafeModeNotVerified(assessment)],
        notices: [.ptSafe(assessment.state)]
      )
    }
    return TransferActionSafetyReport(
      binding: binding,
      payloads: payloads,
      hardlinks: hardlinks,
      entryPoint: entryPoint,
      action: action,
      serverID: serverID,
      serverName: serverName,
      engine: engine,
      ptSafeAssessment: assessment,
      items: blockedItems,
      collisionReport: collisionReport,
      collisionProbeDidFail: collisionProbeDidFail,
      evaluatedAt: assessment.checkedAt ?? evaluatedAt
    )
  }

  /// Live redacted display name aligned with mobile list row fallback semantics.
  func batchDisplayName(for id: TorrentID, secrets: [String]) -> String? {
    guard let payload = payloads[id] else { return nil }
    let redacted = SafetyRedactor.redactTransferTitle(payload.name, secrets: secrets)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard payload.hasNameEvidence, !redacted.isEmpty else {
      return SafetyRedactor.redactTransferTitle(L10n.string("Untitled Torrent"), secrets: secrets)
    }
    return redacted
  }

  /// Creates a transfer action safety report.
  fileprivate init(
    binding: BackendProfileBinding,
    payloads: [TorrentID: ReviewedPayload] = [:],
    hardlinks: BatchHardlinkInspectionSummary = .empty,
    entryPoint: SafetyEntryPoint,
    action: ProtectedTransferAction,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    ptSafeAssessment: PTSafeModeAssessment?,
    items: [TransferSafetyItem],
    collisionReport: CrossSeedCollisionReport,
    collisionProbeDidFail: Bool,
    evaluatedAt: Date
  ) {
    self.entryPoint = entryPoint
    self.action = action
    self.serverID = serverID
    self.serverName = serverName
    self.engine = engine
    self.ptSafeAssessment = ptSafeAssessment
    self.items = items
    self.collisionReport = collisionReport
    self.collisionProbeDidFail = collisionProbeDidFail
    self.evaluatedAt = evaluatedAt
    self.binding = binding
    self.payloads = payloads
    self.hardlinks = hardlinks
  }

  /// Items eligible to proceed without restriction warnings.
  public var eligibleItems: [TransferSafetyItem] {
    items.filter { $0.disposition == .eligible }
  }

  /// Items requiring explicit confirmation because of H&R or collision restrictions.
  public var restrictedItems: [TransferSafetyItem] {
    items.filter { $0.disposition == .restricted }
  }

  /// Items that must not execute.
  public var blockedItems: [TransferSafetyItem] {
    items.filter { $0.disposition == .blocked }
  }

  /// Items already in the requested end state.
  public var alreadySatisfiedItems: [TransferSafetyItem] {
    items.filter { $0.disposition == .alreadySatisfied }
  }

  /// Canonical IDs of eligible items.
  public var eligibleIDs: [TorrentID] { eligibleItems.map(\.id) }
  /// Canonical IDs of restricted items requiring explicit confirmation.
  public var restrictedIDs: [TorrentID] { restrictedItems.map(\.id) }
  /// Canonical IDs of blocked items.
  public var blockedIDs: [TorrentID] { blockedItems.map(\.id) }

  /// Restriction fingerprints for every restricted item, to bind user confirmation cleanly.
  public var confirmationFingerprints: [TorrentID: Set<TransferRestrictionKind>] {
    var result: [TorrentID: Set<TransferRestrictionKind>] = [:]
    for item in restrictedItems {
      result[item.id] = item.restrictionFingerprint
    }
    return result
  }

  /// True when any item carries an H&R warning or protection restriction.
  public var requiresRemovalWarning: Bool {
    items.contains { item in
      item.restrictions.contains { restriction in
        switch restriction {
        case .hitAndRunProtected, .hitAndRunRemovalWarning, .siblingRemovalWarning:
          return true
        case .crossSeedCollision, .incompleteCollisionCheck, .ptSafeModeNotVerified,
          .inventoryUnavailable, .taskMissing:
          return false
        }
      }
    }
  }

  /// Delegates to the shared removal policy to auto-disable deleting remote data on risk.
  public var shouldAutoDisableDeleteLocalData: Bool {
    RemovalConfirmationPolicy.shouldAutoDisableDeleteLocalData(
      requiresRemovalWarning: requiresRemovalWarning,
      hasCollisions: collisionReport.hasCollisions,
      collisionProbeDidFail: collisionProbeDidFail
    )
  }

  /// Delegates to the shared removal policy and blocks empty, missing, incomplete, or unsafe ops.
  public func isConfirmDisabled(deleteLocalData: Bool, isProbingSafety: Bool) -> Bool {
    if RemovalConfirmationPolicy.isConfirmDisabled(
      torrentCount: items.count,
      deleteLocalData: deleteLocalData,
      isProbingSafety: isProbingSafety
    ) {
      return true
    }
    if deleteLocalData && collisionProbeDidFail {
      return true
    }
    if !blockedItems.isEmpty { return true }
    return eligibleItems.isEmpty && restrictedItems.isEmpty
  }

  /// Concise localized, redacted summary of active restrictions across all items.
  public var summaryExplanation: String {
    var parts: [String] = []
    if case .resume = action, let assessment = ptSafeAssessment, !assessment.isVerified {
      parts.append(SensitiveTextRedactor.redactTrackerMessage(assessment.explanation))
    }
    let restrictedCount = restrictedItems.count
    if restrictedCount > 0 {
      parts.append(
        L10n.plural(
          restrictedCount,
          singular: "%lld task requires H&R or collision review.",
          plural: "%lld tasks require H&R or collision review."
        )
      )
    }
    let missingCount = blockedItems.filter { $0.restrictions.contains(.taskMissing) }.count
    if let unavailable = blockedItems.first(where: {
      $0.restrictions.contains(.inventoryUnavailable)
    }) {
      parts.append(unavailable.explanation)
    }
    if missingCount > 0 {
      parts.append(
        L10n.plural(
          missingCount,
          singular: "%lld task is no longer on the server.",
          plural: "%lld tasks are no longer on the server."
        )
      )
    }
    if collisionProbeDidFail {
      parts.append(
        L10n.string(
          "Cross-seed collision verification was incomplete. Deleting remote data is disabled."
        )
      )
    }
    return parts.joined(separator: " ")
  }
}

/// Source payload being evaluated before manual or Share Extension import.
public enum SafetyImportSource: Equatable, Sendable {
  /// Parsed `.torrent` file metadata.
  case torrentFile(TorrentFileMetadata)
  /// Raw `magnet:` URI string.
  case magnetURI(String)
  /// Remote HTTP(S) `.torrent` URL string.
  case remoteURL(String)
}

/// Preflight safety report returned before adding a torrent or magnet link.
public struct ImportSafetyReport: Equatable, Sendable {
  /// Entry point requesting the import check.
  public let entryPoint: SafetyEntryPoint
  /// Target server identifier.
  public let serverID: UUID
  /// Redacted target server name.
  public let serverName: String
  /// Target daemon engine kind.
  public let engine: EngineKind
  /// Fresh PT Safe Mode assessment fetched from the target backend.
  public let ptSafeAssessment: PTSafeModeAssessment
  /// True when the import will be added paused without immediately announcing.
  public let startPaused: Bool
  /// True when submission is permitted under PT Safe Mode rules.
  public let canProceed: Bool
  /// Localized, redacted explanation when `canProceed` is false.
  public let blockReason: String?
  /// Matching local H&R rule that will govern the added transfer, if enabled.
  public let predictedHitAndRunRule: HitAndRunRule?
  /// Matched per-tracker override host, or `nil` when using the default rule.
  public let matchedTrackerHost: String?
  /// Redacted preview payload safe for cross-process display.
  public let preview: RedactedSharedImportPayload

  /// Creates an import safety report.
  public init(
    entryPoint: SafetyEntryPoint,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    ptSafeAssessment: PTSafeModeAssessment,
    startPaused: Bool,
    canProceed: Bool,
    blockReason: String?,
    predictedHitAndRunRule: HitAndRunRule?,
    matchedTrackerHost: String?,
    preview: RedactedSharedImportPayload
  ) {
    self.entryPoint = entryPoint
    self.serverID = serverID
    self.serverName = serverName
    self.engine = engine
    self.ptSafeAssessment = ptSafeAssessment
    self.startPaused = startPaused
    self.canProceed = canProceed
    self.blockReason = blockReason
    self.predictedHitAndRunRule = predictedHitAndRunRule
    self.matchedTrackerHost = matchedTrackerHost
    self.preview = preview
  }
}

/// Outcome of executing a confirmed transfer action after live re-evaluation.
public enum TransferActionExecutionOutcome: Equatable, Sendable {
  /// All permitted target IDs were dispatched cleanly.
  case executed(dispatchedIDs: [TorrentID], report: TransferActionSafetyReport)
  /// Zero mutating RPCs were sent because fresh re-evaluation found unconfirmed restrictions.
  case needsReconfirmation(report: TransferActionSafetyReport)
  /// Zero mutating RPCs were sent because fresh re-evaluation blocked execution.
  case blocked(report: TransferActionSafetyReport)
  /// Nothing needed execution because all targeted tasks were already satisfied.
  case noOp(report: TransferActionSafetyReport)
}

/// Shared, purchase-state-independent safety guard for all mobile entry points.
///
/// Safeguards never consult StoreKit or perform network entitlement checks, guaranteeing identical
/// enforcement across `free`, `pro`, and `revokedPro` states.
public struct MobileSafetyGuard: Sendable {
  /// Whether PT Safe Mode enforcement is enabled locally (defaults to `true`).
  public let ptSafeModeEnabled: Bool
  /// Local Hit & Run policy including per-tracker rule overrides.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Recorded purchase state for audit parity only; never alters safeguard behavior.
  public let purchaseState: MobilePurchaseState

  /// A single-task inspector can be closed or rebound while safety checks suspend.
  var selectionIsCurrent: (@MainActor @Sendable (BackendProfileSnapshot) -> Bool)?

  private func submissionCheck(
    _ snapshot: BackendProfileSnapshot
  ) -> (@Sendable () async -> Bool)? {
    guard let selectionIsCurrent else { return nil }
    return { await selectionIsCurrent(snapshot) }
  }

  /// Creates a mobile safety guard with the supplied local policy settings.
  public init(
    ptSafeModeEnabled: Bool = true,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    purchaseState: MobilePurchaseState = .free
  ) {
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.hitAndRunPolicy = hitAndRunPolicy
    self.purchaseState = purchaseState
  }

  /// Evaluates PT Safe Mode, H&R protection, and collision checks for a single or batch action.
  public func prepareTransferAction(
    targetIDs: [TorrentID],
    action: ProtectedTransferAction,
    entryPoint: SafetyEntryPoint,
    using backend: any TorrentBackend,
    timeout: TimeInterval = 10,
    now: Date = Date()
  ) async -> TransferActionSafetyReport {
    let snapshot = await backend.profileSnapshot
    let profile = snapshot.profile
    let engine = backend.engineKind
    let safeServerName = SafetyRedactor.redactText(
      profile.name,
      secrets: [profile.password]
    )
    let orderedTargetIDs = Self.deduplicatedPreservingOrder(targetIDs)
    let binding = Self.resolveBinding(for: backend, snapshot: snapshot)

    do {
      if let selectionIsCurrent, !(await selectionIsCurrent(snapshot)) {
        throw TransmissionRPCError.profileChanged
      }
      return try await BackendProfileBinding.withBinding(binding) {
        var ptSafeAssessment: PTSafeModeAssessment?
        if case .resume = action {
          let check = submissionCheck(snapshot)
          let verification = await BackendProfileBinding.$submissionAllowed.withValue(check) {
            await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
              using: backend,
              policyEnabled: ptSafeModeEnabled,
              enforceIfUnsafe: true,
              timeout: timeout,
              now: now,
              authorizeEnforcement: { await check?() ?? true }
            )
          }
          ptSafeAssessment = verification.assessment
        }

        let needsTrackerRules =
          action != .resume && hitAndRunPolicy.isEnabled
          && !hitAndRunPolicy.trackerOverrides.isEmpty
        var qbInventory: QBittorrentBackend.SafetyInventory?
        let fetchedTorrents: [Torrent]
        let fetchErrorMessage: String?
        do {
          if orderedTargetIDs.isEmpty {
            fetchedTorrents = []
          } else if let qb = backend as? QBittorrentBackend, needsTrackerRules {
            let source = try await qb.safetyInventory()
            qbInventory = source
            fetchedTorrents = source.snapshots.map { $0.toTorrent() }
          } else {
            // Fetch live inventory with ids: nil so caching backends (e.g. qBittorrent) cannot
            // serve stale H&R timers, ratios, privacy flags, or removed tasks at confirmation time.
            fetchedTorrents = try await backend.getTorrents(
              ids: nil,
              includeFiles: false,
              includeFileStats: nil,
              includePeers: false,
              includePieces: false
            )
          }
          fetchErrorMessage = nil
        } catch {
          fetchedTorrents = []
          fetchErrorMessage = SafetyRedactor.redactError(error, secrets: [profile.password])
        }

        guard TorrentDeltaIdentityIndex(torrents: fetchedTorrents).isUnambiguous else {
          throw TransmissionRPCError.decodingError(
            L10n.string("The daemon returned duplicate task identifiers."))
        }
        var torrentsByID = Dictionary(uniqueKeysWithValues: fetchedTorrents.map { ($0.id, $0) })
        let presentTargets = orderedTargetIDs.compactMap { torrentsByID[$0] }

        var inspectedFiles: [TorrentID: [TorrentFile]] = [:]
        var hardlinks = BatchHardlinkInspectionSummary.empty
        var collisionReport = CrossSeedCollisionReport.empty
        var collisionProbeDidFail = false
        var collisionErrorMessage: String?
        if case .remove(deleteLocalData: true) = action {
          if let fetchErrorMessage {
            collisionProbeDidFail = true
            collisionErrorMessage = fetchErrorMessage
          } else if !presentTargets.isEmpty {
            let collisionResult = await inspectCollisions(
              targets: presentTargets,
              allTorrents: fetchedTorrents,
              using: backend,
              secrets: [profile.password]
            )
            inspectedFiles = collisionResult.files
            if !collisionResult.didFailClosed {
              hardlinks = await HardlinkDetector.inspectBatch(
                torrents: presentTargets, filesByTorrentID: inspectedFiles, profile: profile
              )
            }
            collisionReport = collisionResult.report
            collisionProbeDidFail = collisionResult.didFailClosed || hardlinks.truncated
            collisionErrorMessage = collisionResult.errorMessage
          }
        }

        if needsTrackerRules {
          let affectedIDs = Set(presentTargets.map(\.id) + collisionReport.collisions.map(\.id))
          if let qb = backend as? QBittorrentBackend, let qbInventory {
            let resolved = try await qb.safetyTorrents(in: qbInventory, affectedIDs: affectedIDs)
            torrentsByID.merge(resolved) { _, fresh in fresh }
            collisionReport = collisionReport.refreshingSiblings { id, _ in resolved[id] }
          }
          for id in affectedIDs {
            guard let row = torrentsByID[id], row.telemetry.trackerStats,
              row.trackerStats.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
            else {
              throw TransmissionRPCError.decodingError(L10n.string("Tracker list is incomplete."))
            }
          }
        }

        let items = buildItems(
          orderedTargetIDs: orderedTargetIDs,
          torrentsByID: torrentsByID,
          action: action,
          ptSafeAssessment: ptSafeAssessment,
          collisionReport: collisionReport,
          collisionProbeDidFail: collisionProbeDidFail,
          collisionErrorMessage: collisionErrorMessage,
          fetchErrorMessage: fetchErrorMessage
        )

        var payloads: [TorrentID: ReviewedPayload] = [:]
        for torrent in presentTargets + collisionReport.collisions.map(\.siblingTorrent) {
          payloads[torrent.id] = ReviewedPayload(torrent, files: inspectedFiles[torrent.id])
        }
        return TransferActionSafetyReport(
          binding: binding, payloads: payloads, hardlinks: hardlinks,
          entryPoint: entryPoint,
          action: action,
          serverID: profile.id,
          serverName: safeServerName,
          engine: engine,
          ptSafeAssessment: ptSafeAssessment,
          items: items,
          collisionReport: collisionReport,
          collisionProbeDidFail: collisionProbeDidFail,
          evaluatedAt: now
        )
      }
    } catch {
      let redacted = SafetyRedactor.redactError(error, secrets: [profile.password])
      let items = buildItems(
        orderedTargetIDs: orderedTargetIDs,
        torrentsByID: [:],
        action: action,
        ptSafeAssessment: nil,
        collisionReport: .empty,
        collisionProbeDidFail: action == .remove(deleteLocalData: true),
        collisionErrorMessage: redacted,
        fetchErrorMessage: redacted
      )
      return TransferActionSafetyReport(
        binding: binding,
        entryPoint: entryPoint,
        action: action,
        serverID: profile.id,
        serverName: safeServerName,
        engine: engine,
        ptSafeAssessment: nil,
        items: items,
        collisionReport: .empty,
        collisionProbeDidFail: action == .remove(deleteLocalData: true),
        evaluatedAt: now
      )
    }
  }

  /// Re-evaluates every affected task against live daemon state at confirmation time.
  public func reEvaluateAtConfirmation(
    targetIDs: [TorrentID],
    action: ProtectedTransferAction,
    entryPoint: SafetyEntryPoint,
    using backend: any TorrentBackend,
    timeout: TimeInterval = 10,
    now: Date = Date()
  ) async -> TransferActionSafetyReport {
    await prepareTransferAction(
      targetIDs: targetIDs,
      action: action,
      entryPoint: entryPoint,
      using: backend,
      timeout: timeout,
      now: now
    )
  }

  /// Re-evaluates live safety state and dispatches RPCs only when no block or new restriction hits.
  public func executeConfirmedTransferAction(
    targetIDs: [TorrentID],
    action: ProtectedTransferAction,
    entryPoint: SafetyEntryPoint,
    using backend: any TorrentBackend,
    confirmedReport: TransferActionSafetyReport? = nil,
    timeout: TimeInterval = 10,
    now: Date = Date()
  ) async throws -> TransferActionExecutionOutcome {
    let snapshot = await backend.profileSnapshot
    let binding = Self.resolveBinding(for: backend, snapshot: snapshot)
    if let confirmedReport, confirmedReport.binding != binding {
      throw TransmissionRPCError.profileChanged
    }
    return try await BackendProfileBinding.withBinding(binding) {
      let session = await backend.sessionSyncState
      let report = await reEvaluateAtConfirmation(
        targetIDs: targetIDs,
        action: action,
        entryPoint: entryPoint,
        using: backend,
        timeout: timeout,
        now: now
      )

      if !report.blockedItems.isEmpty {
        return .blocked(report: report)
      }

      if action == .remove(deleteLocalData: true) && report.collisionProbeDidFail {
        return .blocked(report: report)
      }

      guard let confirmedReport, confirmedReport.action == action,
        confirmedReport.entryPoint == entryPoint,
        Set(confirmedReport.items.map(\.id)) == Set(report.items.map(\.id)),
        confirmedReport.blockedItems.isEmpty, !confirmedReport.collisionProbeDidFail,
        confirmedReport.payloads == report.payloads, confirmedReport.hardlinks == report.hardlinks,
        confirmedReport.collisionReport.collisions.map(\.id).sorted()
          == report.collisionReport.collisions.map(\.id).sorted()
      else {
        return .needsReconfirmation(report: report)
      }
      let previous = Dictionary(uniqueKeysWithValues: confirmedReport.items.map { ($0.id, $0) })
      for item in report.restrictedItems {
        guard let prior = previous[item.id],
          item.restrictionFingerprint.isSubset(of: prior.restrictionFingerprint),
          item.hitAndRunEvaluation?.appliedRule == prior.hitAndRunEvaluation?.appliedRule
        else {
          return .needsReconfirmation(report: report)
        }
      }

      let dispatchIDs = report.items.compactMap { item -> TorrentID? in
        switch item.disposition {
        case .eligible, .restricted:
          return item.id
        case .blocked, .alreadySatisfied:
          return nil
        }
      }

      guard !dispatchIDs.isEmpty else {
        return .noOp(report: report)
      }

      try Task.checkCancellation()
      // Discovery settings can change during the final inventory fetch without rotating the
      // profile or session ID. Recheck live flags before validating the session and dispatching.
      let finalPTSafeAssessment: PTSafeModeAssessment?
      if case .resume = action, ptSafeModeEnabled {
        let check = submissionCheck(snapshot)
        let verification: DaemonSafetyOperations.PTSafeModeVerificationResult
        if let check {
          verification = await BackendProfileBinding.withSubmissionCheck(check) {
            await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
              using: backend,
              policyEnabled: true,
              enforceIfUnsafe: false,
              timeout: timeout,
              now: now
            )
          }
        } else {
          verification = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
            using: backend,
            policyEnabled: true,
            enforceIfUnsafe: false,
            timeout: timeout,
            now: now
          )
        }
        try Task.checkCancellation()
        finalPTSafeAssessment = verification.assessment
      } else {
        finalPTSafeAssessment = nil
      }
      guard await backend.profileSnapshot == snapshot, await backend.sessionSyncState == session
      else {
        throw TransmissionRPCError.profileChanged
      }
      if let selectionIsCurrent, !(await selectionIsCurrent(snapshot)) {
        throw TransmissionRPCError.profileChanged
      }
      if let finalPTSafeAssessment, !finalPTSafeAssessment.isVerified {
        return .blocked(report: report.blockingResume(with: finalPTSafeAssessment))
      }
      try await BackendProfileBinding.$submissionAllowed.withValue(submissionCheck(snapshot)) {
        try await BackendProfileBinding.$confirmedSession.withValue(session) {
          switch action {
          case .pause:
            try await backend.stopTorrents(ids: dispatchIDs)
          case .resume:
            try await backend.startTorrents(ids: dispatchIDs)
          case .remove(let deleteLocalData):
            try await backend.removeTorrents(ids: dispatchIDs, deleteLocalData: deleteLocalData)
          }
        }
      }
      return .executed(dispatchedIDs: dispatchIDs, report: report)
    }
  }

  /// Evaluates PT Safe Mode, H&R rules, and redaction for manual or Share Extension imports.
  public func prepareImport(
    source: SafetyImportSource,
    entryPoint: SafetyEntryPoint,
    startPaused: Bool,
    destinationDir: String?,
    using backend: any TorrentBackend,
    timeout: TimeInterval = 10,
    now: Date = Date()
  ) async -> ImportSafetyReport {
    let snapshot = await backend.profileSnapshot
    let profile = snapshot.profile
    let safeServerName = SafetyRedactor.redactText(
      profile.name,
      secrets: [profile.password]
    )
    let binding = Self.resolveBinding(for: backend, snapshot: snapshot)

    let assessment: PTSafeModeAssessment
    do {
      assessment = try await BackendProfileBinding.withBinding(binding) {
        let verification = await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
          using: backend,
          policyEnabled: ptSafeModeEnabled,
          enforceIfUnsafe: !startPaused,
          timeout: timeout,
          now: now
        )
        return verification.assessment
      }
    } catch {
      let redacted = SafetyRedactor.redactError(error, secrets: [profile.password])
      assessment = PTSafeModeEvaluator.evaluate(
        session: nil,
        capabilities: backend.capabilities,
        engine: backend.engineKind,
        policyEnabled: ptSafeModeEnabled,
        unavailableReason: .disconnected(message: redacted),
        checkedAt: now,
        lastErrorMessage: redacted
      )
    }
    let preview = RedactedSharedImportPayload.from(
      source: source,
      profile: profile,
      destinationDir: destinationDir,
      entryPoint: entryPoint,
      ptSafeAssessment: assessment,
      hitAndRunPolicy: hitAndRunPolicy
    )
    let predicted = RedactedSharedImportPayload.predictHitAndRunRule(
      trackerHosts: preview.trackerHosts,
      isPrivate: preview.isPrivate,
      policy: hitAndRunPolicy
    )

    let canProceed: Bool
    let blockReason: String?
    if ptSafeModeEnabled && !startPaused && !assessment.isVerified {
      canProceed = false
      blockReason = assessment.explanation
    } else {
      canProceed = true
      blockReason = nil
    }

    return ImportSafetyReport(
      entryPoint: entryPoint,
      serverID: profile.id,
      serverName: safeServerName,
      engine: profile.engine,
      ptSafeAssessment: assessment,
      startPaused: startPaused,
      canProceed: canProceed,
      blockReason: blockReason,
      predictedHitAndRunRule: predicted.rule,
      matchedTrackerHost: predicted.matchedHost,
      preview: preview
    )
  }

  // MARK: - Helpers

  private static func resolveBinding(
    for backend: any TorrentBackend,
    snapshot: BackendProfileSnapshot
  ) -> BackendProfileBinding {
    let backendID = UInt(bitPattern: ObjectIdentifier(backend))
    if let existing = BackendProfileBinding.current, existing.backendID == backendID {
      return existing
    }
    return BackendProfileBinding(
      backendID: backendID,
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
  }

  private struct CollisionInspectionResult {
    let report: CrossSeedCollisionReport
    let files: [TorrentID: [TorrentFile]]
    let didFailClosed: Bool
    let errorMessage: String?
  }

  private func inspectCollisions(
    targets: [Torrent],
    allTorrents: [Torrent],
    using backend: any TorrentBackend,
    secrets: [String]
  ) async -> CollisionInspectionResult {
    let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
      targets: targets,
      allTorrents: allTorrents
    )
    var filesByID: [TorrentID: [TorrentFile]] = [:]
    for torrent in allTorrents where !torrent.files.isEmpty {
      filesByID[torrent.id] = torrent.files
    }

    var didFailClosed = selection.hasUninspectablePaths || selection.truncatedSiblings
    var errorMessage: String?

    if !selection.allIDs.isEmpty {
      do {
        let fetched = try await backend.getTorrentFileLists(ids: selection.allIDs)
        for (id, files) in fetched {
          filesByID[id] = files
        }
        let targetIDSet = Set(targets.map(\.id))
        let missingTarget = targets.contains { target in
          guard let files = filesByID[target.id] else { return true }
          return !PayloadCollisionDetector.canInspectFiles(files, downloadDir: target.downloadDir)
        }
        let missingSibling = selection.siblingIDs.contains { siblingID in
          guard !targetIDSet.contains(siblingID) else { return false }
          guard let files = filesByID[siblingID], !files.isEmpty else { return true }
          if let sibling = allTorrents.first(where: { $0.id == siblingID }) {
            return !PayloadCollisionDetector.canInspectFiles(
              files,
              downloadDir: sibling.downloadDir
            )
          }
          return !PayloadCollisionDetector.canInspectFiles(files)
        }
        if missingTarget || missingSibling {
          didFailClosed = true
          errorMessage = L10n.string(
            "File lists were incomplete for cross-seed safety verification."
          )
        }
      } catch {
        didFailClosed = true
        errorMessage = SafetyRedactor.redactError(error, secrets: secrets)
      }
    } else if selection.hasUninspectablePaths {
      errorMessage = L10n.string(
        "One or more torrent paths could not be verified safely for deletion."
      )
    }

    let report = PayloadCollisionDetector.detectCollisions(
      targets: targets,
      allTorrents: allTorrents,
      filesByTorrentID: filesByID
    )
    return CollisionInspectionResult(
      report: report,
      files: filesByID,
      didFailClosed: didFailClosed,
      errorMessage: errorMessage
    )
  }

  private func buildItems(
    orderedTargetIDs: [TorrentID],
    torrentsByID: [TorrentID: Torrent],
    action: ProtectedTransferAction,
    ptSafeAssessment: PTSafeModeAssessment?,
    collisionReport: CrossSeedCollisionReport,
    collisionProbeDidFail: Bool,
    collisionErrorMessage: String?,
    fetchErrorMessage: String?
  ) -> [TransferSafetyItem] {
    var collisionsByTargetID: [TorrentID: [CrossSeedCollision]] = [:]
    for collision in collisionReport.collisions {
      for targetID in collision.affectedTargetIDs {
        collisionsByTargetID[targetID, default: []].append(collision)
      }
    }

    return orderedTargetIDs.map { id in
      guard let torrent = torrentsByID[id] else {
        let missingMessage =
          fetchErrorMessage
          ?? L10n.string("This task is no longer available on the server.")
        return TransferSafetyItem(
          id: id,
          redactedName: id.rawValue,
          primaryTrackerHost: nil,
          disposition: .blocked,
          hitAndRunEvaluation: nil,
          restrictions: [fetchErrorMessage == nil ? .taskMissing : .inventoryUnavailable],
          explanation: SensitiveTextRedactor.redactTrackerMessage(missingMessage)
        )
      }

      let safeName = SensitiveTextRedactor.redactTorrentSourceName(
        torrent.name,
        isTransferTitle: true
      )
      let evaluation = hitAndRunPolicy.evaluate(for: torrent)
      var restrictions: [TransferSafetyRestriction] = []
      var explanations: [TransferSafetyItem.Notice] = []
      var disposition: TransferSafetyDisposition = .eligible

      switch action {
      case .pause:
        if !torrent.telemetry.status {
          disposition = .blocked
          restrictions.append(.inventoryUnavailable)
          explanations.append(.key("Status unavailable"))
        } else if torrent.status.isPaused {
          disposition = .alreadySatisfied
          explanations.append(.key("Already paused."))
        } else if evaluation.isProtected && hitAndRunPolicy.confirmBeforePausingProtected {
          disposition = .restricted
          restrictions.append(.hitAndRunProtected(evaluation))
          explanations.append(.hitAndRun(evaluation))
        } else {
          explanations.append(.key("Eligible to pause."))
        }

      case .resume:
        if ptSafeModeEnabled, let assessment = ptSafeAssessment, !assessment.isVerified {
          disposition = .blocked
          restrictions.append(.ptSafeModeNotVerified(assessment))
          explanations.append(.ptSafe(assessment.state))
        } else if torrent.telemetry.status && !torrent.status.isPaused {
          disposition = .alreadySatisfied
          explanations.append(.key("Task is already active."))
        } else {
          explanations.append(.key("Eligible to resume."))
        }

      case .remove(let deleteLocalData):
        if evaluation.requiresRemovalWarning {
          disposition = .restricted
          restrictions.append(.hitAndRunRemovalWarning(evaluation))
          explanations.append(.hitAndRun(evaluation))
        }
        if deleteLocalData {
          let targetCollisions = collisionsByTargetID[id] ?? []
          if !targetCollisions.isEmpty {
            disposition = .restricted
            let siblingNames = targetCollisions.map { collision in
              SensitiveTextRedactor.redactTorrentSourceName(
                collision.siblingTorrent.name,
                isTransferTitle: true
              )
            }
            restrictions.append(
              .crossSeedCollision(
                siblingNames: siblingNames,
                collisionCount: targetCollisions.count
              )
            )
            explanations.append(.sharedPayload(targetCollisions.count))
            for (collision, name) in zip(targetCollisions, siblingNames) {
              let sibling = hitAndRunPolicy.evaluate(for: collision.siblingTorrent)
              guard sibling.requiresRemovalWarning else { continue }
              restrictions.append(.siblingRemovalWarning(collision.id, sibling))
              explanations.append(.sibling(name, sibling))
            }
          }
          if collisionProbeDidFail {
            disposition = .restricted
            let detail =
              collisionErrorMessage
              ?? L10n.string("Cross-seed collision verification was incomplete.")
            restrictions.append(.incompleteCollisionCheck(message: detail))
            if let collisionErrorMessage {
              explanations.append(
                .detail(SensitiveTextRedactor.redactTrackerMessage(collisionErrorMessage)))
            } else {
              explanations.append(.key("Cross-seed collision verification was incomplete."))
            }
          }
        }
        if explanations.isEmpty {
          explanations.append(
            deleteLocalData
              ? .key("Eligible to remove task and remote data.")
              : .key("Eligible to remove task only.")
          )
        }
      }

      return TransferSafetyItem(
        id: id,
        redactedName: safeName,
        primaryTrackerHost: torrent.primaryTrackerHost,
        disposition: disposition,
        hitAndRunEvaluation: evaluation,
        restrictions: restrictions,
        notices: explanations
      )
    }
  }

  private static func deduplicatedPreservingOrder(_ ids: [TorrentID]) -> [TorrentID] {
    var seen = Set<TorrentID>()
    var result: [TorrentID] = []
    result.reserveCapacity(ids.count)
    for id in ids where seen.insert(id).inserted {
      result.append(id)
    }
    return result
  }
}
