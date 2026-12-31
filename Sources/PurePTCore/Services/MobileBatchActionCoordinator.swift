import Foundation
import Observation

/// Target transfer frozen when initiating a mobile multi-select batch action.
public struct MobileBatchTarget: Identifiable, Hashable, Equatable, Sendable {
  /// Server-scoped canonical task identifier.
  public let scopedID: ScopedTorrentID
  /// Owning server profile UUID.
  public let serverID: UUID
  /// Canonical or fallback torrent identifier.
  public let torrentID: TorrentID
  /// Passkey-redacted display name for confirmation and outcome rows.
  public let redactedName: String
  /// Status observed when the user selected this task, if available.
  public let observedStatus: TorrentStatus?

  /// Stable identifier matching `scopedID`.
  public var id: ScopedTorrentID { scopedID }

  /// Creates a `MobileBatchTarget`.
  public init(
    serverID: UUID,
    torrentID: TorrentID,
    name: String,
    observedStatus: TorrentStatus? = nil
  ) {
    self.scopedID = ScopedTorrentID(serverID: serverID, torrentID: torrentID)
    self.serverID = serverID
    self.torrentID = torrentID
    let safe = SensitiveTextRedactor.redactTorrentSourceName(name, isTransferTitle: true)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.redactedName = safe.isEmpty ? L10n.string("Untitled Torrent") : safe
    self.observedStatus = observedStatus
  }
}

/// Multi-select batch action supported on iPhone and iPad.
public enum MobileBatchAction: Equatable, Hashable, Sendable {
  /// Pause selected transfers after per-task H&R checks.
  case pause
  /// Resume selected transfers after PT Safe Mode verification.
  case resume
  /// Remove selected transfers, keeping task removal distinct from deleting remote data.
  case remove(deleteLocalData: Bool)

  /// Corresponding `ProtectedTransferAction` evaluated by `MobileSafetyGuard`.
  public var protectedTransferAction: ProtectedTransferAction {
    switch self {
    case .pause:
      return .pause
    case .resume:
      return .resume
    case .remove(let deleteLocalData):
      return .remove(deleteLocalData: deleteLocalData)
    }
  }

  /// Localized display title for confirmation headers and buttons.
  public var localizedTitle: String {
    switch self {
    case .pause:
      return L10n.string("Pause Tasks")
    case .resume:
      return L10n.string("Resume Tasks")
    case .remove(let deleteLocalData):
      return deleteLocalData
        ? L10n.string("Remove Tasks & Delete Data")
        : L10n.string("Remove Tasks Only")
    }
  }

  /// Localized concise confirm button title.
  public var confirmButtonTitle: String {
    switch self {
    case .pause:
      return L10n.string("Pause Eligible")
    case .resume:
      return L10n.string("Resume Eligible")
    case .remove(let deleteLocalData):
      return deleteLocalData
        ? L10n.string("Delete Data & Remove")
        : L10n.string("Remove Tasks")
    }
  }

  /// True when this action deletes remote payload files in addition to removing tasks.
  public var deletesLocalData: Bool {
    if case .remove(let deleteLocalData) = self {
      return deleteLocalData
    }
    return false
  }
}

/// Structured, redacted reason explaining why a batch item is blocked from execution.
public enum MobileBatchBlockReason: Equatable, Hashable, Sendable {
  /// Active Hit & Run protection blocks pausing this task in a batch.
  case hitAndRunProtected(summary: String)
  /// Hit & Run removal risk blocks removing this task in a batch.
  case hitAndRunRemovalWarning(summary: String)
  /// Deleting remote data overlaps with cross-seeded sibling tasks.
  case crossSeedCollision(siblingNames: [String], count: Int)
  /// A cross-seeded sibling sharing this payload is H&R-protected.
  case siblingHitAndRunProtected(siblingName: String, summary: String)
  /// Cross-seed collision verification could not finish completely (fail-closed).
  case incompleteCollisionCheck(message: String)
  /// PT Safe Mode is not verified disabled on the server.
  case ptSafeModeBlocked(message: String)
  /// Target server could not be reached during preview or re-evaluation.
  case serverOffline(message: String)
  /// Target server profile was removed.
  case serverMissing
  /// Target server connection or credentials changed before dispatch.
  case serverChanged
  /// Saved Keychain credentials could not be read for this server.
  case credentialUnavailable(message: String)
  /// Task is no longer present on the remote server.
  case taskMissing
  /// Task identity is noncanonical or no longer matches the reviewed transfer.
  case unverifiedTarget
  /// Live task title no longer matches the transfer selected by the user.
  case targetChanged(previousName: String)
  /// Required server inventory could not be retrieved.
  case inventoryUnavailable(message: String)

  /// True when the block represents a transient server/inventory outage eligible for retry.
  public var isRetryableOutage: Bool {
    switch self {
    case .serverOffline, .inventoryUnavailable:
      return true
    case .hitAndRunProtected, .hitAndRunRemovalWarning, .crossSeedCollision,
      .siblingHitAndRunProtected, .incompleteCollisionCheck, .ptSafeModeBlocked,
      .serverMissing, .serverChanged, .credentialUnavailable, .taskMissing, .unverifiedTarget,
      .targetChanged:
      return false
    }
  }

  /// Localized, redacted human-readable explanation.
  public var localizedDescription: String {
    switch self {
    case .hitAndRunProtected(let summary):
      return summary.isEmpty
        ? L10n.string("Blocked by Hit & Run protection.")
        : L10n.format("H&R protected: %@", SensitiveTextRedactor.redactSensitiveText(summary))
    case .hitAndRunRemovalWarning(let summary):
      return summary.isEmpty
        ? L10n.string("Blocked due to Hit & Run removal risk.")
        : L10n.format("H&R removal risk: %@", SensitiveTextRedactor.redactSensitiveText(summary))
    case .crossSeedCollision(let siblingNames, let count):
      let redacted = siblingNames.prefix(3).map(SensitiveTextRedactor.redactSensitiveText)
      if redacted.isEmpty {
        return L10n.plural(
          count,
          singular: "Shares payload data with %lld other task.",
          plural: "Shares payload data with %lld other tasks."
        )
      }
      return L10n.format(
        "Shares payload data with %lld other task(s): %@",
        count,
        redacted.joined(separator: ", ")
      )
    case .siblingHitAndRunProtected(let siblingName, let summary):
      return L10n.format(
        "Cross-seed sibling %@ is H&R protected: %@",
        SensitiveTextRedactor.redactSensitiveText(siblingName),
        SensitiveTextRedactor.redactSensitiveText(summary)
      )
    case .incompleteCollisionCheck(let message):
      return SensitiveTextRedactor.redactSensitiveText(message)
    case .ptSafeModeBlocked(let message):
      return SensitiveTextRedactor.redactSensitiveText(message)
    case .serverOffline(let message):
      return message.isEmpty
        ? L10n.string("Server is offline.")
        : SensitiveTextRedactor.redactSensitiveText(message)
    case .serverMissing:
      return L10n.string("Server profile was removed.")
    case .serverChanged:
      return L10n.string("Server configuration changed before sending.")
    case .credentialUnavailable(let message):
      return SensitiveTextRedactor.redactSensitiveText(message)
    case .taskMissing:
      return L10n.string("Task is no longer on the server.")
    case .unverifiedTarget:
      return L10n.string("Task identifier could not be verified safely.")
    case .targetChanged(let previousName):
      let safePrevious = SensitiveTextRedactor.redactSensitiveText(previousName)
      return L10n.format(
        "Task changed since selection (was \"%@\"). Refresh and select it again before confirming.",
        safePrevious
      )
    case .inventoryUnavailable(let message):
      return message.isEmpty
        ? L10n.string("Could not read server inventory.")
        : SensitiveTextRedactor.redactSensitiveText(message)
    }
  }
}

/// Preview eligibility classification for a single batch target.
public enum MobileBatchItemPreviewDisposition: Equatable, Sendable {
  /// Passed safety checks and will be re-verified immediately before dispatch.
  case eligible
  /// Excluded from dispatch because of an H&R, collision, PT Safe, or availability restriction.
  case blocked(MobileBatchBlockReason)
  /// Already in the requested end state.
  case alreadySatisfied
}

/// Per-task preview row inside a server-grouped batch confirmation.
public struct MobileBatchPreviewItem: Identifiable, Equatable, Sendable {
  /// Stable composite identifier matching `target.scopedID`.
  public var id: ScopedTorrentID { target.scopedID }
  /// Frozen target task.
  public let target: MobileBatchTarget
  /// Preview eligibility disposition.
  public let disposition: MobileBatchItemPreviewDisposition
  /// All safety block reasons attached to this item (preserves multi-restriction warnings).
  public let blockReasons: [MobileBatchBlockReason]

  /// True when eligible for dispatch.
  public var isEligible: Bool {
    if case .eligible = disposition { return true }
    return false
  }

  /// Primary block reason when blocked.
  public var blockReason: MobileBatchBlockReason? {
    if let first = blockReasons.first { return first }
    if case .blocked(let reason) = disposition { return reason }
    return nil
  }

  /// Creates a `MobileBatchPreviewItem`.
  public init(
    target: MobileBatchTarget,
    disposition: MobileBatchItemPreviewDisposition,
    blockReasons: [MobileBatchBlockReason]? = nil
  ) {
    self.target = target
    self.disposition = disposition
    if let blockReasons {
      self.blockReasons = blockReasons
    } else if case .blocked(let reason) = disposition {
      self.blockReasons = [reason]
    } else {
      self.blockReasons = []
    }
  }
}

/// Per-server group rendered inside the batch confirmation sheet.
public struct MobileBatchServerPreview: Identifiable, Equatable, Sendable {
  /// Server profile UUID.
  public var id: UUID { serverID }
  /// Owning server profile UUID.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Redacted RPC/API endpoint display string.
  public let redactedEndpoint: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// SHA-256 connection token frozen at preview time.
  public let connectionToken: String
  /// True when the server responded cleanly during preview.
  public let isServerReachable: Bool
  /// Optional server-level outage or configuration error message.
  public let serverMessage: String?
  /// True when cross-seed collision verification failed closed on this server.
  public let collisionProbeDidFail: Bool
  /// All selected tasks belonging to this server.
  public let items: [MobileBatchPreviewItem]

  fileprivate var reviewedScope: TransferActionSafetyReport.ReviewedScope?
  fileprivate var selectionTargets: [ScopedTorrentID: MobileBatchTarget] = [:]

  /// Eligible items scheduled for live re-verification and dispatch.
  public var eligibleItems: [MobileBatchPreviewItem] {
    items.filter(\.isEligible)
  }

  /// Blocked items that will never be submitted.
  public var blockedItems: [MobileBatchPreviewItem] {
    items.filter {
      if case .blocked = $0.disposition { return true }
      return false
    }
  }

  /// Items already in the requested end state.
  public var alreadySatisfiedItems: [MobileBatchPreviewItem] {
    items.filter {
      if case .alreadySatisfied = $0.disposition { return true }
      return false
    }
  }

  /// Creates a `MobileBatchServerPreview`.
  public init(
    serverID: UUID,
    serverName: String,
    redactedEndpoint: String,
    engine: EngineKind,
    connectionToken: String,
    isServerReachable: Bool,
    serverMessage: String? = nil,
    collisionProbeDidFail: Bool = false,
    items: [MobileBatchPreviewItem]
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.redactedEndpoint = SensitiveTextRedactor.redactSensitiveText(redactedEndpoint)
    self.engine = engine
    self.connectionToken = connectionToken
    self.isServerReachable = isServerReachable
    self.serverMessage = serverMessage.map(SensitiveTextRedactor.redactSensitiveText)
    self.collisionProbeDidFail = collisionProbeDidFail
    self.items = items
  }
}

/// Complete server-grouped confirmation snapshot for a mobile batch action.
public struct MobileBatchPreview: Identifiable, Equatable, Sendable {
  /// Stable preview identifier.
  public let id: UUID
  /// Action being confirmed.
  public let action: MobileBatchAction
  /// Ordered deduplicated targets captured for this preview.
  public let originalTargets: [MobileBatchTarget]
  /// Whether this preview was generated to retry failed items from an earlier batch.
  public let isRetryPreview: Bool
  /// Deterministic server-grouped preview sections.
  public let serverGroups: [MobileBatchServerPreview]
  /// Timestamp when this preview was evaluated.
  public let evaluatedAt: Date

  /// Total selected items across all servers.
  public var totalSelectedCount: Int {
    serverGroups.reduce(0) { $0 + $1.items.count }
  }

  /// Total eligible items across all servers.
  public var totalEligibleCount: Int {
    serverGroups.reduce(0) { $0 + $1.eligibleItems.count }
  }

  /// Total blocked items across all servers.
  public var totalBlockedCount: Int {
    serverGroups.reduce(0) { $0 + $1.blockedItems.count }
  }

  /// Total already-satisfied items across all servers.
  public var totalAlreadySatisfiedCount: Int {
    serverGroups.reduce(0) { $0 + $1.alreadySatisfiedItems.count }
  }

  /// True when at least one eligible task can be dispatched.
  public var canExecute: Bool {
    totalEligibleCount > 0
  }

  /// True when any server has an offline or unreachable outage with retryable items.
  public var hasOfflineServer: Bool {
    serverGroups.contains { !$0.isServerReachable }
  }

  /// True when any server reported an incomplete cross-seed collision check.
  public var hasIncompleteCollisionCheck: Bool {
    serverGroups.contains { $0.collisionProbeDidFail }
  }

  /// Creates a `MobileBatchPreview`.
  public init(
    id: UUID = UUID(),
    action: MobileBatchAction,
    originalTargets: [MobileBatchTarget],
    isRetryPreview: Bool = false,
    serverGroups: [MobileBatchServerPreview],
    evaluatedAt: Date = Date()
  ) {
    self.id = id
    self.action = action
    self.originalTargets = originalTargets
    self.isRetryPreview = isRetryPreview
    self.serverGroups = serverGroups
    self.evaluatedAt = evaluatedAt
  }
}

/// Terminal outcome status for a single task inside a batch execution.
public enum MobileBatchItemOutcomeStatus: Equatable, Sendable {
  /// Command succeeded on the target server.
  case succeeded
  /// Item was blocked by safety checks and never submitted.
  case blocked(MobileBatchBlockReason)
  /// Item was already in the desired end state; no command was sent.
  case skippedAlreadySatisfied
  /// Command failed or target server was unreachable (`isUncertain` marks connection drop).
  case failed(message: String, isUncertain: Bool)
  /// Operation was cancelled before sending to the server.
  case cancelled
}

/// Per-task outcome recorded after executing a batch action.
public struct MobileBatchItemOutcome: Identifiable, Equatable, Sendable {
  /// Composite identifier matching `target.scopedID`.
  public var id: ScopedTorrentID { target.scopedID }
  /// Frozen target task.
  public let target: MobileBatchTarget
  /// Outcome status.
  public let status: MobileBatchItemOutcomeStatus
  /// All safety block reasons when blocked (preserves multi-restriction warnings).
  public let blockReasons: [MobileBatchBlockReason]

  /// Creates a `MobileBatchItemOutcome`.
  public init(
    target: MobileBatchTarget,
    status: MobileBatchItemOutcomeStatus,
    blockReasons: [MobileBatchBlockReason]? = nil
  ) {
    self.target = target
    self.status = status
    if let blockReasons {
      self.blockReasons = blockReasons
    } else if case .blocked(let reason) = status {
      self.blockReasons = [reason]
    } else {
      self.blockReasons = []
    }
  }
}

/// Per-server outcome group returned after executing a batch action.
public struct MobileBatchServerResult: Identifiable, Equatable, Sendable {
  /// Server profile UUID.
  public var id: UUID { serverID }
  /// Owning server profile UUID.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Individual task outcomes on this server.
  public let outcomes: [MobileBatchItemOutcome]

  /// Creates a `MobileBatchServerResult`.
  public init(
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    outcomes: [MobileBatchItemOutcome]
  ) {
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.engine = engine
    self.outcomes = outcomes
  }
}

/// Aggregate result of executing a mobile batch action across one or more servers.
public struct MobileBatchExecutionResult: Identifiable, Equatable, Sendable {
  /// Stable execution identifier.
  public let id: UUID
  /// Executed batch action.
  public let action: MobileBatchAction
  /// Per-server outcome groups.
  public let serverResults: [MobileBatchServerResult]
  /// True when cancellation interrupted part or all of the batch.
  public let wasCancelled: Bool
  /// Timestamp when execution finished.
  public let finishedAt: Date

  /// All item outcomes flattened across servers.
  public var allOutcomes: [MobileBatchItemOutcome] {
    serverResults.flatMap(\.outcomes)
  }

  /// Count of tasks whose commands succeeded.
  public var succeededCount: Int {
    allOutcomes.filter {
      if case .succeeded = $0.status { return true }
      return false
    }.count
  }

  /// Count of tasks that failed (including unreachable servers).
  public var failedCount: Int {
    allOutcomes.filter {
      if case .failed = $0.status { return true }
      return false
    }.count
  }

  /// Count of tasks blocked by safety rules.
  public var blockedCount: Int {
    allOutcomes.filter {
      if case .blocked = $0.status { return true }
      return false
    }.count
  }

  /// Count of tasks skipped because they were already in the desired state.
  public var skippedCount: Int {
    allOutcomes.filter {
      if case .skippedAlreadySatisfied = $0.status { return true }
      return false
    }.count
  }

  /// Count of tasks cancelled before dispatch.
  public var cancelledCount: Int {
    allOutcomes.filter {
      if case .cancelled = $0.status { return true }
      return false
    }.count
  }

  /// True when at least one task succeeded and at least one task failed, was blocked, or cancelled.
  public var hasPartialFailure: Bool {
    let anyFailure = failedCount > 0 || blockedCount > 0 || cancelledCount > 0
    return succeededCount > 0 && anyFailure
  }

  /// Strictly failed, non-uncertain targets eligible for retry without repeating successes.
  public var retryableTargets: [MobileBatchTarget] {
    allOutcomes.compactMap { outcome in
      if case .failed(_, let isUncertain) = outcome.status, !isUncertain {
        return outcome.target
      }
      return nil
    }
  }

  /// Creates a `MobileBatchExecutionResult`.
  public init(
    id: UUID = UUID(),
    action: MobileBatchAction,
    serverResults: [MobileBatchServerResult],
    wasCancelled: Bool,
    finishedAt: Date = Date()
  ) {
    self.id = id
    self.action = action
    self.serverResults = serverResults
    self.wasCancelled = wasCancelled
    self.finishedAt = finishedAt
  }
}

/// Live server resolution snapshot supplied immediately before previewing or executing a batch.
public struct MobileBatchResolvedServer: Sendable {
  /// Current server profile metadata.
  public let profile: ServerProfile
  /// Redacted Keychain credential warning, if unreadable.
  public let credentialLoadWarning: String?
  /// Backend actor bound strictly to this server profile.
  public let backend: (any TorrentBackend)?

  /// Creates a `MobileBatchResolvedServer`.
  public init(
    profile: ServerProfile,
    credentialLoadWarning: String? = nil,
    backend: (any TorrentBackend)?
  ) {
    self.profile = profile
    self.credentialLoadWarning = credentialLoadWarning
    self.backend = backend
  }
}

/// Coordinates server-grouped previews, H&R/PT safety checks, execution, and failed-only retries
/// for mobile multi-select batch actions.
@MainActor
@Observable
public final class MobileBatchActionCoordinator {
  /// Lifecycle state of the batch confirmation and execution sheet.
  public enum State: Equatable, Sendable {
    /// No batch action sheet is open.
    case idle
    /// Evaluating live safety checks across affected servers.
    case preparing(action: MobileBatchAction, targetCount: Int)
    /// Server-grouped confirmation ready for review.
    case preview(MobileBatchPreview)
    /// Executing eligible items across reachable servers.
    case executing(MobileBatchPreview)
    /// Execution finished with per-server outcomes and optional failed-only retry.
    case completed(MobileBatchExecutionResult)
  }

  /// Current coordinator state.
  public private(set) var state: State = .idle
  /// True while re-running live collision and H&R checks after toggling remote data deletion.
  public private(set) var isUpdatingPreview: Bool = false

  /// Resolves the live server snapshot and backend for a given server profile UUID.
  @ObservationIgnored public var resolveServer: @Sendable (UUID) async -> MobileBatchResolvedServer?
  /// Supplies the active purchase-state-independent `MobileSafetyGuard`.
  @ObservationIgnored public var safetyGuardProvider: @MainActor () -> MobileSafetyGuard
  /// Optional callback invoked after execution with the set of servers that had dispatched items.
  @ObservationIgnored public var onAfterExecution: (@MainActor (Set<UUID>) async -> Void)?
  /// Optional synchronization hook invoked immediately before each server RPC dispatch.
  @ObservationIgnored public var beforeServerDispatch:
    (@Sendable (UUID, [TorrentID]) async -> Void)?

  private let maxConcurrentServers: Int
  private let requestTimeout: TimeInterval
  private let now: @Sendable () -> Date
  private var generation: UInt64 = 0
  /// Revalidate the saved profile even when the backend is an isolated actor.
  @ObservationIgnored public var serverIsCurrent: @MainActor @Sendable (ServerProfile) -> Bool = {
    _ in true
  }
  private var previewTask: Task<MobileBatchPreview, Never>?
  private var activeTask: Task<MobileBatchExecutionResult, Never>?

  /// Creates a `MobileBatchActionCoordinator`.
  public init(
    maxConcurrentServers: Int = 3,
    requestTimeout: TimeInterval = 10,
    now: @escaping @Sendable () -> Date = Date.init,
    resolveServer: @escaping @Sendable (UUID) async -> MobileBatchResolvedServer? = { _ in nil },
    safetyGuardProvider: @escaping @MainActor () -> MobileSafetyGuard = { MobileSafetyGuard() }
  ) {
    self.maxConcurrentServers = max(1, maxConcurrentServers)
    self.requestTimeout =
      requestTimeout.isFinite && requestTimeout > 0 ? requestTimeout : 10
    self.now = now
    self.resolveServer = resolveServer
    self.safetyGuardProvider = safetyGuardProvider
  }

  private func currentSafetyGuard() -> MobileSafetyGuard {
    var guardSnapshot = safetyGuardProvider()
    let original = guardSnapshot.selectionIsCurrent
    let pt = guardSnapshot.ptSafeModeEnabled
    let hr = guardSnapshot.hitAndRunPolicy
    let token = generation
    guardSnapshot.selectionIsCurrent = { [weak self] snapshot in
      guard let self, generation == token, !Task.isCancelled,
        original?(snapshot) ?? true, serverIsCurrent(snapshot.profile)
      else { return false }
      let current = safetyGuardProvider()
      return current.ptSafeModeEnabled == pt && current.hitAndRunPolicy == hr
    }
    return guardSnapshot
  }

  /// Evaluates live safety checks per server and transitions to `.preview`.
  public func preparePreview(
    action: MobileBatchAction,
    targets: [MobileBatchTarget],
    isRetryPreview: Bool = false
  ) async {
    let uniqueTargets = Self.deduplicatedTargets(targets)
    guard !uniqueTargets.isEmpty else {
      cancel()
      return
    }

    previewTask?.cancel()
    activeTask?.cancel()
    generation &+= 1
    let expectedGen = generation
    isUpdatingPreview = false
    state = .preparing(action: action, targetCount: uniqueTargets.count)

    let guardSnapshot = currentSafetyGuard()
    let preview = await buildPreview(
      action: action,
      targets: uniqueTargets,
      safetyGuard: guardSnapshot,
      isRetryPreview: isRetryPreview
    )
    guard generation == expectedGen, !Task.isCancelled else { return }
    state = .preview(preview)
  }

  /// Switches between removing tasks only and deleting remote data, re-running live safety probes.
  public func switchRemovalDeleteLocalData(_ deleteLocalData: Bool) async {
    guard case .preview(let currentPreview) = state,
      case .remove(let existingDelete) = currentPreview.action,
      existingDelete != deleteLocalData
    else {
      return
    }

    previewTask?.cancel()
    activeTask?.cancel()
    generation &+= 1
    let expectedGen = generation
    let nextAction = MobileBatchAction.remove(deleteLocalData: deleteLocalData)
    let targets = currentPreview.originalTargets
    let isRetry = currentPreview.isRetryPreview
    let guardSnapshot = currentSafetyGuard()

    isUpdatingPreview = true
    let updatedPreview = await buildPreview(
      action: nextAction,
      targets: targets,
      safetyGuard: guardSnapshot,
      isRetryPreview: isRetry
    )
    guard generation == expectedGen, !Task.isCancelled else { return }
    isUpdatingPreview = false
    state = .preview(updatedPreview)
  }

  /// Executes eligible items from the confirmed preview after live re-verification per server.
  @discardableResult
  public func executeConfirmedPreview() async -> MobileBatchExecutionResult? {
    guard case .preview(let preview) = state, !isUpdatingPreview, preview.canExecute else {
      return nil
    }

    generation &+= 1
    let expectedGen = generation
    state = .executing(preview)
    let guardSnapshot = currentSafetyGuard()
    let resolver = resolveServer
    let beforeDispatch = beforeServerDispatch
    let timeout = requestTimeout
    let clock = now
    let maxConcurrency = maxConcurrentServers

    let task = Task<MobileBatchExecutionResult, Never> {
      var resultsByServer: [UUID: MobileBatchServerResult] = [:]
      let groups = preview.serverGroups

      await withTaskGroup(of: MobileBatchServerResult.self) { taskGroup in
        var nextIndex = 0

        func enqueueNext() {
          while nextIndex < groups.count {
            let group = groups[nextIndex]
            nextIndex += 1
            if Task.isCancelled {
              resultsByServer[group.serverID] = Self.cancelledServerResult(for: group)
              continue
            }
            taskGroup.addTask {
              await Self.executeServerGroup(
                group: group,
                action: preview.action,
                safetyGuard: guardSnapshot,
                resolveServer: resolver,
                beforeServerDispatch: beforeDispatch,
                timeout: timeout,
                now: clock
              )
            }
            break
          }
        }

        var started = 0
        while started < maxConcurrency && nextIndex < groups.count {
          enqueueNext()
          started += 1
        }

        for await serverResult in taskGroup {
          resultsByServer[serverResult.serverID] = serverResult
          enqueueNext()
        }
      }

      let ordered = groups.compactMap { resultsByServer[$0.serverID] }
      let anyCancelled =
        Task.isCancelled
        || ordered.contains { result in
          result.outcomes.contains { outcome in
            if case .cancelled = outcome.status { return true }
            return false
          }
        }
      return MobileBatchExecutionResult(
        action: preview.action,
        serverResults: ordered,
        wasCancelled: anyCancelled,
        finishedAt: clock()
      )
    }

    activeTask = task
    let result = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    guard generation == expectedGen else {
      return nil
    }
    activeTask = nil
    state = .completed(result)

    let affectedServerIDs = Set(
      result.serverResults.compactMap { serverResult -> UUID? in
        let hadSuccessOrUncertain = serverResult.outcomes.contains { outcome in
          switch outcome.status {
          case .succeeded: return true
          case .failed(_, let isUncertain): return isUncertain
          case .blocked, .skippedAlreadySatisfied, .cancelled: return false
          }
        }
        return hadSuccessOrUncertain ? serverResult.serverID : nil
      }
    )
    if !affectedServerIDs.isEmpty {
      await onAfterExecution?(affectedServerIDs)
    }
    return result
  }

  /// Prepares a fresh safety-checked preview containing ONLY failed, non-uncertain items.
  public func prepareRetryForFailedItems() async {
    switch state {
    case .completed(let result):
      let retryTargets = result.retryableTargets
      guard !retryTargets.isEmpty else { return }
      await preparePreview(action: result.action, targets: retryTargets, isRetryPreview: true)
    case .preview(let preview) where preview.isRetryPreview && !isUpdatingPreview:
      // Recheck only the previous failure set, even if every server was still offline.
      await preparePreview(
        action: preview.action, targets: preview.originalTargets, isRetryPreview: true)
    default:
      return
    }
  }

  /// Stop pending dispatches while retaining completed outcomes and refresh callbacks.
  public func cancelRemaining() {
    activeTask?.cancel()
  }

  /// Cancels any active preparation or execution and resets the coordinator to `.idle`.
  public func cancel() {
    generation &+= 1
    previewTask?.cancel()
    previewTask = nil
    activeTask?.cancel()
    activeTask = nil
    isUpdatingPreview = false
    state = .idle
  }

  // MARK: - Preview Helpers

  private func buildPreview(
    action: MobileBatchAction,
    targets: [MobileBatchTarget],
    safetyGuard: MobileSafetyGuard,
    isRetryPreview: Bool
  ) async -> MobileBatchPreview {
    let task = Task {
      await collectPreview(
        action: action, targets: targets, safetyGuard: safetyGuard,
        isRetryPreview: isRetryPreview)
    }
    previewTask = task
    defer { if previewTask == task { previewTask = nil } }
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  private func collectPreview(
    action: MobileBatchAction,
    targets: [MobileBatchTarget],
    safetyGuard: MobileSafetyGuard,
    isRetryPreview: Bool
  ) async -> MobileBatchPreview {
    let grouped = Dictionary(grouping: targets, by: \.serverID)
    let resolver = resolveServer
    let timeout = requestTimeout
    let clock = now
    let maxConcurrency = maxConcurrentServers
    let serverIDs = Array(grouped.keys)

    var previewsByID: [UUID: MobileBatchServerPreview] = [:]

    await withTaskGroup(of: MobileBatchServerPreview.self) { taskGroup in
      var nextIndex = 0

      func enqueueNext() {
        guard !Task.isCancelled, nextIndex < serverIDs.count else { return }
        let serverID = serverIDs[nextIndex]
        nextIndex += 1
        let serverTargets = grouped[serverID] ?? []
        taskGroup.addTask {
          await Self.evaluateServerPreview(
            serverID: serverID,
            targets: serverTargets,
            action: action,
            safetyGuard: safetyGuard,
            resolveServer: resolver,
            timeout: timeout,
            now: clock
          )
        }
      }

      var started = 0
      while started < maxConcurrency && nextIndex < serverIDs.count {
        enqueueNext()
        started += 1
      }

      for await group in taskGroup {
        previewsByID[group.serverID] = group
        enqueueNext()
      }
    }

    let orderedGroups = previewsByID.values.sorted { lhs, rhs in
      let compared = lhs.serverName.localizedStandardCompare(rhs.serverName)
      if compared != .orderedSame { return compared == .orderedAscending }
      return lhs.serverID.uuidString < rhs.serverID.uuidString
    }

    // Preserve selection order and original redacted selection titles so switching modes
    // or rechecking cannot silently rebase a changed target onto a replacement title.
    let redactedSelectionTargets = Dictionary(
      uniqueKeysWithValues: orderedGroups.flatMap { group in
        group.items.map { item in
          (item.id, group.selectionTargets[item.id] ?? item.target)
        }
      }
    )
    return MobileBatchPreview(
      action: action,
      originalTargets: targets.compactMap { redactedSelectionTargets[$0.id] },
      isRetryPreview: isRetryPreview,
      serverGroups: orderedGroups,
      evaluatedAt: clock()
    )
  }

  private nonisolated static func evaluateServerPreview(
    serverID: UUID,
    targets: [MobileBatchTarget],
    action: MobileBatchAction,
    safetyGuard: MobileSafetyGuard,
    resolveServer: @Sendable (UUID) async -> MobileBatchResolvedServer?,
    timeout: TimeInterval,
    now: @Sendable () -> Date
  ) async -> MobileBatchServerPreview {
    guard let resolved = await resolveServer(serverID) else {
      return MobileBatchServerPreview(
        serverID: serverID,
        serverName: L10n.string("Removed Server"),
        redactedEndpoint: "",
        engine: .transmission,
        connectionToken: "",
        isServerReachable: false,
        serverMessage: MobileBatchBlockReason.serverMissing.localizedDescription,
        items: targets.map {
          MobileBatchPreviewItem(target: $0, disposition: .blocked(.serverMissing))
        }
      )
    }

    let profile = resolved.profile
    let secrets = [profile.password]
    let targets = targets.map { target in
      MobileBatchTarget(
        serverID: target.serverID, torrentID: target.torrentID,
        name: SafetyRedactor.redactTransferTitle(target.redactedName, secrets: secrets),
        observedStatus: target.observedStatus)
    }
    let safeName = MobileTorrentImporter.displayText(profile.name, secrets: secrets)
    let safeEndpoint = profile.redactedRPCEndpoint

    if let warning = resolved.credentialLoadWarning {
      let reason = MobileBatchBlockReason.credentialUnavailable(message: warning)
      return MobileBatchServerPreview(
        serverID: serverID,
        serverName: safeName,
        redactedEndpoint: safeEndpoint,
        engine: profile.engine,
        connectionToken: profile.fleetConnectionToken,
        isServerReachable: false,
        serverMessage: reason.localizedDescription,
        items: targets.map {
          MobileBatchPreviewItem(target: $0, disposition: .blocked(reason))
        }
      )
    }

    guard let backend = resolved.backend else {
      let reason = MobileBatchBlockReason.serverOffline(
        message: L10n.string("Server is unavailable.")
      )
      return MobileBatchServerPreview(
        serverID: serverID,
        serverName: safeName,
        redactedEndpoint: safeEndpoint,
        engine: profile.engine,
        connectionToken: profile.fleetConnectionToken,
        isServerReachable: false,
        serverMessage: reason.localizedDescription,
        items: targets.map {
          MobileBatchPreviewItem(target: $0, disposition: .blocked(reason))
        }
      )
    }

    var canonicalIDs: [TorrentID] = []
    var nonCanonicalSet = Set<TorrentID>()
    for target in targets {
      if target.torrentID.isCanonicalInfoHash {
        canonicalIDs.append(target.torrentID)
      } else {
        nonCanonicalSet.insert(target.torrentID)
      }
    }

    if canonicalIDs.isEmpty {
      return MobileBatchServerPreview(
        serverID: serverID,
        serverName: safeName,
        redactedEndpoint: safeEndpoint,
        engine: profile.engine,
        connectionToken: profile.fleetConnectionToken,
        isServerReachable: true,
        items: targets.map {
          MobileBatchPreviewItem(target: $0, disposition: .blocked(.unverifiedTarget))
        }
      )
    }

    let report = await safetyGuard.prepareTransferAction(
      targetIDs: canonicalIDs,
      action: action.protectedTransferAction,
      entryPoint: .batchAction,
      using: backend,
      timeout: timeout,
      now: now()
    )

    // Probes exclude the selected IDs from sibling checks. Each pass removes at least
    // one blocked or changed task, so the final probe covers precisely the eligible deletion set.
    let targetsByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.torrentID, $0) })
    var reviewed = report
    var reportItemsByID = Dictionary(uniqueKeysWithValues: report.items.map { ($0.id, $0) })
    var siblingNamesByID = makeSiblingNamesByID(from: report)
    var liveTargetsByID: [TorrentID: MobileBatchTarget] = [:]
    var changedTargetPreviousNames: [TorrentID: String] = [:]

    func inspectReviewedItems(
      _ currentReport: TransferActionSafetyReport,
      baseline: TransferActionSafetyReport?
    ) {
      for item in currentReport.items where !nonCanonicalSet.contains(item.id) {
        guard let target = targetsByID[item.id] else { continue }
        let isMissingOrUnavailable =
          item.restrictions.contains(.taskMissing)
          || item.restrictions.contains(.inventoryUnavailable)
        guard !isMissingOrUnavailable,
          let liveRedactedName = currentReport.batchDisplayName(for: item.id, secrets: secrets)
        else { continue }
        let liveTarget = MobileBatchTarget(
          serverID: target.serverID,
          torrentID: target.torrentID,
          name: liveRedactedName,
          observedStatus: target.observedStatus
        )
        liveTargetsByID[item.id] = liveTarget
        let payloadChanged =
          baseline.map { !$0.reviewedScope.matches(item.id, in: currentReport) } ?? false
        if liveTarget.redactedName != target.redactedName || payloadChanged {
          changedTargetPreviousNames[item.id] = target.redactedName
        }
      }
    }

    inspectReviewedItems(report, baseline: nil)

    while action.deletesLocalData, !Task.isCancelled {
      let eligible = reviewed.eligibleItems.map(\.id).filter {
        changedTargetPreviousNames[$0] == nil
      }
      guard !eligible.isEmpty, eligible.count < reviewed.items.count else { break }
      let nextReviewed = await safetyGuard.prepareTransferAction(
        targetIDs: eligible, action: action.protectedTransferAction,
        entryPoint: .batchAction, using: backend, timeout: timeout, now: now())
      inspectReviewedItems(nextReviewed, baseline: reviewed)
      reviewed = nextReviewed
      for item in reviewed.items { reportItemsByID[item.id] = item }
      siblingNamesByID.merge(makeSiblingNamesByID(from: reviewed)) { _, new in new }
    }
    let initialInventoryUnavailable =
      !report.items.isEmpty
      && report.items.allSatisfy { $0.restrictions.contains(.inventoryUnavailable) }
    let latestInventoryUnavailable =
      !reviewed.items.isEmpty
      && reviewed.items.allSatisfy { $0.restrictions.contains(.inventoryUnavailable) }
    let allInventoryUnavailable = initialInventoryUnavailable || latestInventoryUnavailable
    let serverMessage: String?
    if initialInventoryUnavailable {
      serverMessage = report.items.first?.explanation
    } else if latestInventoryUnavailable {
      serverMessage = reviewed.items.first?.explanation
    } else if reviewed.collisionProbeDidFail {
      serverMessage = L10n.string(
        "Cross-seed collision verification was incomplete. Deleting remote data is blocked."
      )
    } else {
      serverMessage = nil
    }

    let previewItems = targets.map { target -> MobileBatchPreviewItem in
      if nonCanonicalSet.contains(target.torrentID) {
        return MobileBatchPreviewItem(target: target, disposition: .blocked(.unverifiedTarget))
      }
      guard let item = reportItemsByID[target.torrentID] else {
        return MobileBatchPreviewItem(target: target, disposition: .blocked(.taskMissing))
      }
      let displayTarget = liveTargetsByID[target.torrentID] ?? target
      let (disposition, reasons) = mapDispositionAndReasons(
        from: item,
        siblingNamesByID: siblingNamesByID,
        secrets: secrets,
        allInventoryUnavailable: allInventoryUnavailable
      )
      if let previousName = changedTargetPreviousNames[target.torrentID] {
        let changedReason = MobileBatchBlockReason.targetChanged(previousName: previousName)
        return MobileBatchPreviewItem(
          target: displayTarget,
          disposition: .blocked(changedReason),
          blockReasons: [changedReason] + reasons
        )
      }
      return MobileBatchPreviewItem(
        target: displayTarget,
        disposition: disposition,
        blockReasons: reasons
      )
    }

    var preview = MobileBatchServerPreview(
      serverID: serverID,
      serverName: safeName,
      redactedEndpoint: safeEndpoint,
      engine: profile.engine,
      connectionToken: profile.fleetConnectionToken,
      isServerReachable: !allInventoryUnavailable,
      serverMessage: serverMessage,
      collisionProbeDidFail: reviewed.collisionProbeDidFail,
      items: previewItems
    )
    preview.reviewedScope = reviewed.reviewedScope
    preview.selectionTargets = Dictionary(
      uniqueKeysWithValues: targets.map { ($0.scopedID, $0) }
    )
    return preview
  }

  private nonisolated static var removalChanged: MobileBatchBlockReason {
    .incompleteCollisionCheck(
      message: L10n.string(
        "Safety conditions changed before removal. Review the updated warning and confirm again."))
  }

  private nonisolated static func makeSiblingNamesByID(
    from report: TransferActionSafetyReport
  ) -> [TorrentID: String] {
    var names: [TorrentID: String] = [:]
    for collision in report.collisionReport.collisions {
      names[collision.id] = SensitiveTextRedactor.redactTorrentSourceName(
        collision.siblingTorrent.name,
        isTransferTitle: true
      )
    }
    return names
  }

  private nonisolated static func mapDispositionAndReasons(
    from item: TransferSafetyItem,
    siblingNamesByID: [TorrentID: String],
    secrets: [String],
    allInventoryUnavailable: Bool
  ) -> (MobileBatchItemPreviewDisposition, [MobileBatchBlockReason]) {
    switch item.disposition {
    case .eligible:
      return (.eligible, [])
    case .alreadySatisfied:
      return (.alreadySatisfied, [])
    case .restricted, .blocked:
      let reasons = mapBlockReasons(
        from: item,
        siblingNamesByID: siblingNamesByID,
        secrets: secrets,
        treatInventoryAsOffline: allInventoryUnavailable
      )
      let primary = reasons.first ?? .inventoryUnavailable(message: item.explanation)
      return (.blocked(primary), reasons)
    }
  }

  private nonisolated static func ptBlockReason(
    _ assessment: PTSafeModeAssessment
  ) -> MobileBatchBlockReason {
    if case .unavailable(.disconnected) = assessment.state {
      return .serverOffline(message: assessment.explanation)
    }
    return .ptSafeModeBlocked(message: assessment.explanation)
  }

  private nonisolated static func mapBlockReasons(
    from item: TransferSafetyItem,
    siblingNamesByID: [TorrentID: String],
    secrets: [String],
    treatInventoryAsOffline: Bool
  ) -> [MobileBatchBlockReason] {
    guard !item.restrictions.isEmpty else {
      return [.inventoryUnavailable(message: item.explanation)]
    }
    return item.restrictions.map { restriction in
      switch restriction {
      case .ptSafeModeNotVerified(let assessment):
        return ptBlockReason(assessment)
      case .hitAndRunProtected(let evaluation):
        return .hitAndRunProtected(summary: evaluation.detailedRemainingDescription)
      case .hitAndRunRemovalWarning(let evaluation):
        return .hitAndRunRemovalWarning(summary: evaluation.detailedRemainingDescription)
      case .siblingRemovalWarning(let siblingID, let evaluation):
        let siblingName = siblingNamesByID[siblingID] ?? L10n.string("Cross-seed sibling")
        return .siblingHitAndRunProtected(
          siblingName: SafetyRedactor.redactTransferTitle(siblingName, secrets: secrets),
          summary: evaluation.detailedRemainingDescription
        )
      case .crossSeedCollision(let siblingNames, let count):
        return .crossSeedCollision(
          siblingNames: siblingNames.map {
            SafetyRedactor.redactTransferTitle($0, secrets: secrets)
          },
          count: count)
      case .incompleteCollisionCheck(let message):
        return .incompleteCollisionCheck(message: message)
      case .inventoryUnavailable:
        return treatInventoryAsOffline
          ? .serverOffline(message: item.explanation)
          : .inventoryUnavailable(message: item.explanation)
      case .taskMissing:
        return .taskMissing
      }
    }
  }

  // MARK: - Execution Helpers

  private nonisolated static func executeServerGroup(
    group: MobileBatchServerPreview,
    action: MobileBatchAction,
    safetyGuard: MobileSafetyGuard,
    resolveServer: @Sendable (UUID) async -> MobileBatchResolvedServer?,
    beforeServerDispatch: (@Sendable (UUID, [TorrentID]) async -> Void)?,
    timeout: TimeInterval,
    now: @Sendable () -> Date
  ) async -> MobileBatchServerResult {
    var outcomesByID: [ScopedTorrentID: MobileBatchItemOutcome] = [:]
    var candidates: [MobileBatchTarget] = []

    for item in group.items {
      switch item.disposition {
      case .eligible:
        candidates.append(item.target)
      case .alreadySatisfied:
        outcomesByID[item.id] = MobileBatchItemOutcome(
          target: item.target,
          status: .skippedAlreadySatisfied
        )
      case .blocked(let reason):
        let allReasons = item.blockReasons.isEmpty ? [reason] : item.blockReasons
        let hasTargetChanged = allReasons.contains {
          if case .targetChanged = $0 { return true }
          return false
        }
        if !hasTargetChanged && allReasons.contains(where: \.isRetryableOutage) {
          let combined = allReasons.map(\.localizedDescription).joined(separator: " ")
          outcomesByID[item.id] = MobileBatchItemOutcome(
            target: item.target,
            status: .failed(message: combined, isUncertain: false),
            blockReasons: allReasons
          )
        } else {
          outcomesByID[item.id] = MobileBatchItemOutcome(
            target: item.target,
            status: .blocked(reason),
            blockReasons: allReasons
          )
        }
      }
    }

    func finalize() -> MobileBatchServerResult {
      let ordered = group.items.compactMap { outcomesByID[$0.id] }
      return MobileBatchServerResult(
        serverID: group.serverID,
        serverName: group.serverName,
        engine: group.engine,
        outcomes: ordered
      )
    }

    guard !candidates.isEmpty else {
      return finalize()
    }

    if Task.isCancelled {
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(target: target, status: .cancelled)
      }
      return finalize()
    }

    guard let resolved = await resolveServer(group.serverID) else {
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .blocked(.serverMissing)
        )
      }
      return finalize()
    }

    if let warning = resolved.credentialLoadWarning {
      let reason = MobileBatchBlockReason.credentialUnavailable(message: warning)
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .blocked(reason)
        )
      }
      return finalize()
    }

    guard resolved.profile.fleetConnectionToken == group.connectionToken,
      resolved.profile.engine == group.engine
    else {
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .blocked(.serverChanged)
        )
      }
      return finalize()
    }

    guard let backend = resolved.backend else {
      let reason = MobileBatchBlockReason.serverOffline(
        message: L10n.string("Server is offline.")
      )
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .failed(message: reason.localizedDescription, isUncertain: false)
        )
      }
      return finalize()
    }

    let snapshot = await backend.profileSnapshot
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
    // A new backend must complete the initial 409 challenge or cookie login before
    // pinning the session across the entire safety probe and mutation.
    if await backend.sessionSyncState.sessionID == nil {
      _ = try? await BackendProfileBinding.withBinding(binding) {
        try await backend.getSession(timeout: timeout)
      }
    }
    let confirmedSession = await backend.sessionSyncState

    let candidateIDs = candidates.map(\.torrentID)
    let freshReport = await BackendProfileBinding.$current.withValue(binding) {
      await safetyGuard.prepareTransferAction(
        targetIDs: candidateIDs,
        action: action.protectedTransferAction,
        entryPoint: .batchAction,
        using: backend,
        timeout: timeout,
        now: now()
      )
    }

    if Task.isCancelled {
      for target in candidates {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(target: target, status: .cancelled)
      }
      return finalize()
    }

    let freshSiblingNamesByID = makeSiblingNamesByID(from: freshReport)
    let freshByID = Dictionary(uniqueKeysWithValues: freshReport.items.map { ($0.id, $0) })
    let allUnavailable = freshReport.items.allSatisfy {
      $0.restrictions.contains(.inventoryUnavailable)
    }
    var dispatchTargets: [MobileBatchTarget] = []

    for target in candidates {
      guard let item = freshByID[target.torrentID] else {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .blocked(.taskMissing)
        )
        continue
      }
      switch item.disposition {
      case .eligible:
        // The same hash may now refer to a re-added task. Non-deleting actions
        // can still run for unchanged targets. Data deletion checks the whole group below.
        if !action.deletesLocalData,
          group.reviewedScope?.matches(target.torrentID, in: freshReport) != true
        {
          outcomesByID[target.scopedID] = MobileBatchItemOutcome(
            target: target, status: .blocked(.unverifiedTarget))
          continue
        }
        dispatchTargets.append(target)
      case .alreadySatisfied:
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .skippedAlreadySatisfied
        )
      case .restricted, .blocked:
        let reasons = mapBlockReasons(
          from: item,
          siblingNamesByID: freshSiblingNamesByID,
          secrets: [resolved.profile.password],
          treatInventoryAsOffline: allUnavailable
        )
        let primary = reasons.first ?? .inventoryUnavailable(message: item.explanation)
        if reasons.contains(where: \.isRetryableOutage) {
          let combined = reasons.map(\.localizedDescription).joined(separator: " ")
          outcomesByID[target.scopedID] = MobileBatchItemOutcome(
            target: target,
            status: .failed(message: combined, isUncertain: false),
            blockReasons: reasons
          )
        } else {
          outcomesByID[target.scopedID] = MobileBatchItemOutcome(
            target: target,
            status: .blocked(primary),
            blockReasons: reasons
          )
        }
      }
    }

    guard !dispatchTargets.isEmpty else {
      return finalize()
    }

    // A narrowed deletion can destroy files belonging to a newly blocked target.
    // Never dispatch until the exact scope and payload are confirmed again.
    if action.deletesLocalData,
      dispatchTargets.count != candidates.count || group.reviewedScope != freshReport.reviewedScope
    {
      for target in dispatchTargets {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target, status: .blocked(removalChanged))
      }
      return finalize()
    }

    let dispatchIDs = dispatchTargets.map(\.torrentID)
    await beforeServerDispatch?(group.serverID, dispatchIDs)

    // Discovery settings can change during inventory without rotating the login.
    // Recheck without changing settings, then validate the live profile and session below.
    if action == .resume, safetyGuard.ptSafeModeEnabled, !Task.isCancelled {
      let verification = await BackendProfileBinding.$current.withValue(binding) {
        await DaemonSafetyOperations.assessOrEnforcePTSafeMode(
          using: backend, enforceIfUnsafe: false, timeout: timeout, now: now())
      }
      if !verification.assessment.isVerified, !Task.isCancelled {
        let reason = ptBlockReason(verification.assessment)
        // No start RPC has been sent. Only a disconnected read can be retried.
        let status: MobileBatchItemOutcomeStatus =
          reason.isRetryableOutage
          ? .failed(message: reason.localizedDescription, isUncertain: false)
          : .blocked(reason)
        for target in dispatchTargets {
          outcomesByID[target.scopedID] = MobileBatchItemOutcome(
            target: target, status: status, blockReasons: [reason])
        }
        return finalize()
      }
    }

    if Task.isCancelled {
      for target in dispatchTargets {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(target: target, status: .cancelled)
      }
      return finalize()
    }

    let allowSubmission: @Sendable () async -> Bool = {
      guard !Task.isCancelled, snapshot.profile.id == group.serverID,
        snapshot.profile.fleetConnectionToken == group.connectionToken
      else { return false }
      return await safetyGuard.selectionIsCurrent?(snapshot) ?? true
    }
    guard await allowSubmission(), await backend.profileSnapshot == snapshot,
      await backend.sessionSyncState == confirmedSession
    else {
      for target in dispatchTargets {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .blocked(.serverChanged)
        )
      }
      return finalize()
    }

    do {
      try Task.checkCancellation()
      try await BackendProfileBinding.withSubmissionCheck(allowSubmission) {
        try await BackendProfileBinding.withBinding(binding) {
          try await BackendProfileBinding.$confirmedSession.withValue(confirmedSession) {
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
      }
      for target in dispatchTargets {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(target: target, status: .succeeded)
      }
    } catch {
      let message = SafetyRedactor.redactError(error, secrets: [resolved.profile.password])
      let uncertain = BatchFailureCategory.classify(error: error).isUncertainAfterDispatch
      for target in dispatchTargets {
        outcomesByID[target.scopedID] = MobileBatchItemOutcome(
          target: target,
          status: .failed(message: message, isUncertain: uncertain)
        )
      }
    }

    return finalize()
  }

  private nonisolated static func cancelledServerResult(
    for group: MobileBatchServerPreview
  ) -> MobileBatchServerResult {
    let outcomes = group.items.map { item -> MobileBatchItemOutcome in
      switch item.disposition {
      case .eligible:
        return MobileBatchItemOutcome(target: item.target, status: .cancelled)
      case .alreadySatisfied:
        return MobileBatchItemOutcome(target: item.target, status: .skippedAlreadySatisfied)
      case .blocked(let reason):
        let allReasons = item.blockReasons.isEmpty ? [reason] : item.blockReasons
        return MobileBatchItemOutcome(
          target: item.target,
          status: .blocked(reason),
          blockReasons: allReasons
        )
      }
    }
    return MobileBatchServerResult(
      serverID: group.serverID,
      serverName: group.serverName,
      engine: group.engine,
      outcomes: outcomes
    )
  }

  private static func deduplicatedTargets(_ targets: [MobileBatchTarget]) -> [MobileBatchTarget] {
    var seen = Set<ScopedTorrentID>()
    var result: [MobileBatchTarget] = []
    result.reserveCapacity(targets.count)
    for target in targets where seen.insert(target.scopedID).inserted {
      result.append(target)
    }
    return result
  }
}
