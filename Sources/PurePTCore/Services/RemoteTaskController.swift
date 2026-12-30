import Foundation
import Observation

/// Redacted, preformatted display row for a file inside an inspected task.
public struct TaskFilePresentation: Identifiable, Equatable, Sendable {
  /// Zero-based file index within the torrent.
  public let id: Int
  /// Passkey-redacted relative file path.
  public let name: String
  /// Total file length in bytes.
  public let length: Int64
  /// Completed byte count for this file.
  public let bytesCompleted: Int64
  /// Completion fraction in `0...1`.
  public let progress: Double
  /// Preformatted percentage string.
  public let progressText: String
  /// Preformatted total file size.
  public let sizeText: String
  /// Preformatted downloaded size.
  public let completedSizeText: String
  /// Whether this file is selected for download.
  public let wanted: Bool
  /// File download priority.
  public let priority: TorrentFilePriority

  /// Creates a redacted file presentation row.
  public init(index: Int, file: TorrentFile, stat: TorrentFileStat?) {
    self.id = index
    self.name = SensitiveTextRedactor.redactSensitiveText(file.name)
    self.length = max(0, file.length)
    let rawCompleted = stat?.bytesCompleted ?? file.bytesCompleted
    self.bytesCompleted = min(self.length, max(0, rawCompleted))
    let fraction = self.length > 0 ? Double(self.bytesCompleted) / Double(self.length) : 1.0
    self.progress = fraction.isFinite ? min(1.0, max(0.0, fraction)) : 0.0
    self.progressText = Formatters.percent(self.progress)
    self.sizeText = Formatters.compactBytes(self.length)
    self.completedSizeText = Formatters.compactBytes(self.bytesCompleted)
    self.wanted = stat?.wanted ?? true
    let rawPriority = stat?.priority ?? 0
    if rawPriority < 0 {
      self.priority = .low
    } else if rawPriority > 0 {
      self.priority = .high
    } else {
      self.priority = .normal
    }
  }
}

/// Redacted, preformatted display row for a tracker inside an inspected task.
public struct TaskTrackerPresentation: Identifiable, Equatable, Sendable {
  /// Stable tracker row identifier derived from tracker id and tier.
  public let id: Int
  /// Tracker tier index.
  public let tier: Int
  /// Normalized tracker hostname with no passkey or credentials.
  public let host: String
  /// Passkey-redacted announce URL safe for display.
  public let redactedAnnounceURL: String
  /// Localized tracker announce state label.
  public let announceStateLabel: String
  /// True when the tracker has announced at least once.
  public let hasAnnounced: Bool
  /// True when the most recent announce succeeded.
  public let lastAnnounceSucceeded: Bool
  /// Passkey-redacted message from the most recent announce attempt.
  public let redactedLastAnnounceResult: String
  /// Unix timestamp of the next scheduled announce (`0` when unknown).
  public let nextAnnounceTime: TimeInterval
  /// Formatted seeder count with a dash for unavailable data.
  public let seederCountText: String
  /// Formatted leecher count with a dash for unavailable data.
  public let leecherCountText: String
  /// Formatted completed download count with a dash for unavailable data.
  public let downloadCountText: String
  /// Offline diagnosis matched against `TrackerErrorDictionary`, if failing and recognized.
  public let errorDiagnosis: TrackerErrorDiagnosis?

  /// True when this tracker is currently reporting an announce failure.
  public var hasError: Bool {
    hasAnnounced && !lastAnnounceSucceeded
  }

  /// Creates a redacted tracker presentation row.
  public init(
    stat: TrackerStat,
    errorDictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) {
    self.id = stat.id
    self.tier = stat.tier
    self.host = SensitiveTextRedactor.redactSensitiveText(stat.displayHost)
    self.redactedAnnounceURL = stat.redactedAnnounceURL
    self.announceStateLabel = stat.announceStateLabel
    self.hasAnnounced = stat.hasAnnounced
    self.lastAnnounceSucceeded = stat.lastAnnounceSucceeded
    self.redactedLastAnnounceResult = SensitiveTextRedactor.redactTrackerMessage(
      stat.lastAnnounceResult)
    self.nextAnnounceTime = stat.nextAnnounceTime
    self.seederCountText = stat.seederCount >= 0 ? "\(stat.seederCount)" : "—"
    self.leecherCountText = stat.leecherCount >= 0 ? "\(stat.leecherCount)" : "—"
    self.downloadCountText = stat.downloadCount >= 0 ? "\(stat.downloadCount)" : "—"
    if stat.hasAnnounced && !stat.lastAnnounceSucceeded && !stat.lastAnnounceResult.isEmpty {
      self.errorDiagnosis = errorDictionary.diagnose(
        rawError: redactedLastAnnounceResult,
        locale: locale
      )
    } else {
      self.errorDiagnosis = nil
    }
  }
}

/// Safe, passkey-redacted error diagnosis derived from the shared `TrackerErrorDictionary`.
public struct TaskErrorDiagnosisPresentation: Equatable, Sendable {
  /// Localized summary title (from dictionary entry or generic fallback).
  public let title: String
  /// Localized explanation of what happened.
  public let explanation: String
  /// Localized recommended action to resolve the issue, if available.
  public let action: String?
  /// Passkey-redacted raw error text from the daemon or tracker.
  public let redactedSourceMessage: String
  /// True when matched by an entry in `TrackerErrorDictionary`.
  public let matchedDictionaryEntry: Bool
  /// Matched `TrackerErrorDictionary` entry ID, if recognized.
  public let entryID: String?
  /// Semantic category tag from the dictionary, if recognized.
  public let category: String?

  /// Builds a redacted error diagnosis presentation for `torrent`, or `nil` when healthy.
  public static func make(
    for torrent: Torrent,
    errorDictionary: TrackerErrorDictionary = .shared,
    locale: String = L10n.currentLocale
  ) -> TaskErrorDiagnosisPresentation? {
    guard torrent.hasError else { return nil }
    let rawCandidate = rawErrorCandidate(for: torrent)
    let redacted = SensitiveTextRedactor.redactTrackerMessage(rawCandidate)
    if let match = errorDictionary.diagnose(rawError: redacted, locale: locale) {
      return TaskErrorDiagnosisPresentation(
        title: match.title,
        explanation: match.explanation,
        action: match.action,
        redactedSourceMessage: match.redactedSourceMessage,
        matchedDictionaryEntry: true,
        entryID: match.entryID,
        category: match.category
      )
    }
    let fallbackMessage =
      redacted.isEmpty
      ? SensitiveTextRedactor.redactTrackerMessage(
        torrent.displayErrorMessage ?? L10n.string("Unknown tracker error", locale: locale))
      : redacted
    return TaskErrorDiagnosisPresentation(
      title: torrent.error == 3
        ? L10n.string("Local Error", locale: locale)
        : L10n.string("Transfer Error", locale: locale),
      explanation: fallbackMessage,
      action: torrent.error == 3
        ? nil
        : L10n.string(
          "Check tracker status and retry reannounce after resolving any connection issue.",
          locale: locale
        ),
      redactedSourceMessage: fallbackMessage,
      matchedDictionaryEntry: false,
      entryID: nil,
      category: nil
    )
  }

  private static func rawErrorCandidate(for torrent: Torrent) -> String {
    let trimmedError = torrent.errorString.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedError.isEmpty {
      return trimmedError
    }
    if let failing = torrent.trackerStats.first(where: {
      $0.hasAnnounced && !$0.lastAnnounceSucceeded
        && !$0.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) {
      return failing.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if torrent.error != 0,
      let fallback = torrent.trackerStats.first(where: {
        !$0.lastAnnounceSucceeded
          && !$0.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    {
      return fallback.lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return torrent.displayErrorMessage ?? ""
  }
}

/// Complete redacted presentation snapshot for the single-task inspector screen.
public struct TaskDetailPresentation: Equatable, Identifiable, Sendable {
  /// Canonical torrent identifier.
  public let id: TorrentID
  /// Passkey-redacted task display name.
  public let name: String
  /// Server profile ID owning this task.
  public let serverID: UUID
  /// Passkey-redacted server display name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Passkey-redacted RPC/API endpoint for this server.
  public let redactedEndpoint: String
  /// Current torrent lifecycle status.
  public let status: TorrentStatus
  /// Localized status label.
  public let stateLabel: String
  /// SF Symbol name representing current status.
  public let stateSymbolName: String
  /// True when the torrent reports a local or tracker error.
  public let hasError: Bool
  /// Completion fraction in `0...1`, or `nil` when metadata size is unavailable.
  public let progress: Double?
  /// Formatted completion percentage.
  public let progressText: String
  /// Formatted total/selected size.
  public let totalSizeText: String
  /// Formatted downloaded bytes.
  public let downloadedText: String
  /// Formatted uploaded bytes.
  public let uploadedText: String
  /// Formatted download speed.
  public let downloadRateText: String
  /// Formatted upload speed.
  public let uploadRateText: String
  /// Formatted share ratio.
  public let ratioText: String
  /// Formatted ETA.
  public let etaText: String
  /// Formatted connected peers summary.
  public let peersText: String
  /// Passkey-redacted download directory path.
  public let downloadDir: String
  /// Unix timestamp when the torrent was added.
  public let addedDate: TimeInterval
  /// The localized date the torrent was added, or an em dash if unavailable.
  public let addedDateText: String
  /// Redacted labels associated with this task.
  public let labels: [String]
  /// Whether the torrent is private (`nil` if unknown).
  public let isPrivate: Bool?
  /// True when the daemon reported file metadata for this task.
  public let filesLoaded: Bool
  /// Redacted file rows.
  public let files: [TaskFilePresentation]
  /// Redacted tracker rows sorted by tier.
  public let trackers: [TaskTrackerPresentation]
  /// Safe error diagnosis matched via `TrackerErrorDictionary`, if in error state.
  public let errorDiagnosis: TaskErrorDiagnosisPresentation?
  /// Active Hit & Run evaluation for this task.
  public let hitAndRunEvaluation: HitAndRunEvaluation
  /// True when pausing is currently meaningful and supported.
  public let canPause: Bool
  /// True when resuming is currently meaningful and supported.
  public let canResume: Bool
  /// True when manual reannounce is supported and allowed for this task.
  public let canReannounce: Bool
  /// Localized reason explaining why reannounce is disabled, if applicable.
  public let reannounceUnavailableReason: String?

  /// Builds a full task detail presentation from a `Torrent` and server context.
  public init(
    torrent: Torrent,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    redactedEndpoint: String = "",
    capabilities: BackendCapabilities,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    errorDictionary: TrackerErrorDictionary = .shared,
    filesLoaded: Bool = false,
    secrets: [String] = [],
    locale: String = L10n.currentLocale
  ) {
    self.id = torrent.id
    let rawName = SensitiveTextRedactor.redactTorrentSourceName(
      torrent.name,
      isTransferTitle: true
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    self.name =
      torrent.telemetry.name && !rawName.isEmpty
      ? rawName
      : L10n.string("Untitled Torrent", locale: locale)
    self.serverID = serverID
    self.serverName = SafetyRedactor.redactText(serverName, secrets: secrets)
    self.engine = engine
    self.redactedEndpoint = SafetyRedactor.redactText(redactedEndpoint, secrets: secrets)
    self.status = torrent.status
    self.hasError = torrent.hasError
    self.stateLabel = torrent.telemetry.status ? torrent.status.label : "—"
    self.stateSymbolName =
      torrent.hasError
      ? "exclamationmark.triangle.fill"
      : (torrent.telemetry.status ? torrent.status.symbolName : "questionmark.circle")

    let metadataSizeMissing =
      torrent.totalSize == 0
      && torrent.sizeWhenDone == 0
      && !torrent.hasAllFilesUnwanted
      && torrent.status != .check
      && torrent.percentDone == 0
    let hasProgress =
      torrent.status == .check ? torrent.telemetry.recheck : torrent.telemetry.progress
    if metadataSizeMissing || !hasProgress {
      self.progress = nil
      self.progressText = "—"
    } else {
      let displayed = torrent.displayedProgress
      self.progress = displayed
      self.progressText = Formatters.percent(displayed)
    }

    self.totalSizeText =
      metadataSizeMissing ? "—" : Formatters.compactBytes(torrent.effectiveTotalBytes)
    self.downloadedText = Formatters.compactBytes(max(0, torrent.downloadedEver))
    self.uploadedText = Formatters.compactBytes(max(0, torrent.uploadedEver))
    self.downloadRateText =
      torrent.telemetry.download ? Formatters.compactSpeed(torrent.rateDownload) : "—"
    self.uploadRateText =
      torrent.telemetry.upload ? Formatters.compactSpeed(torrent.rateUpload) : "—"

    if torrent.uploadRatio == -2 || torrent.uploadRatio == .infinity {
      self.ratioText = "∞"
    } else if !torrent.telemetry.ratio || torrent.uploadRatio.isNaN || torrent.uploadRatio < 0 {
      self.ratioText = "—"
    } else {
      self.ratioText = Formatters.ratio(torrent.uploadRatio)
    }
    self.etaText = torrent.eta < 0 ? "—" : Formatters.eta(torrent.eta)
    self.peersText = Formatters.count(max(0, torrent.peersConnected), locale: locale)
    self.downloadDir = SafetyRedactor.redactText(torrent.downloadDir, secrets: secrets)
    self.addedDate = torrent.addedDate
    self.addedDateText =
      torrent.addedDate.isFinite && torrent.addedDate > 0
      ? Formatters.absoluteDate(torrent.addedDate, locale: locale)
      : "—"
    self.labels = torrent.labels.map { SafetyRedactor.redactText($0, secrets: secrets) }
    self.isPrivate = torrent.isPrivateUnknown ? nil : torrent.isPrivate
    self.filesLoaded = filesLoaded || !torrent.files.isEmpty

    self.files = torrent.files.enumerated().map { index, file in
      let stat = index < torrent.fileStats.count ? torrent.fileStats[index] : nil
      return TaskFilePresentation(index: index, file: file, stat: stat)
    }
    self.trackers = torrent.trackerStats
      .sorted { ($0.tier, $0.id) < ($1.tier, $1.id) }
      .map { TaskTrackerPresentation(stat: $0, errorDictionary: errorDictionary, locale: locale) }
    self.errorDiagnosis = TaskErrorDiagnosisPresentation.make(
      for: torrent,
      errorDictionary: errorDictionary,
      locale: locale
    )
    self.hitAndRunEvaluation = hitAndRunPolicy.evaluate(for: torrent)

    let statusKnown = torrent.telemetry.status
    self.canPause = statusKnown ? !torrent.status.isPaused : true
    self.canResume = statusKnown ? torrent.status.isPaused : true

    if !capabilities.supportsReannounce {
      self.canReannounce = false
      self.reannounceUnavailableReason = L10n.string(
        "This server does not support manual reannounce.",
        locale: locale
      )
    } else if statusKnown && torrent.status.isPaused {
      self.canReannounce = false
      self.reannounceUnavailableReason = L10n.string(
        "Resume this task before reannouncing to trackers.",
        locale: locale
      )
    } else {
      self.canReannounce = true
      self.reannounceUnavailableReason = nil
    }
  }
}

/// Action initiated from the single-task inspector.
public enum TaskControlAction: Equatable, Sendable {
  /// Pause the inspected task.
  case pause
  /// Resume the inspected task.
  case resume
  /// Reannounce the inspected task to its trackers.
  case reannounce
  /// Remove the inspected task, optionally deleting remote data.
  case remove(deleteLocalData: Bool)
}

/// Redacted outcome message displayed after a task control action completes or fails.
public enum TaskControlFeedback: Equatable, Sendable {
  /// Action succeeded.
  case succeeded(message: String)
  /// Action failed or was blocked safely.
  case failed(message: String)

  /// Localized message safe for UI display.
  public var message: String {
    switch self {
    case .succeeded(let message), .failed(let message):
      return message
    }
  }

  /// True when the feedback represents a failure or blocked action.
  public var isError: Bool {
    if case .failed = self { return true }
    return false
  }
}

/// Pending confirmation state for removing a single task (distinct from deleting remote data).
public struct TaskRemovalConfirmationState: Equatable, Sendable {
  /// Target server UUID captured when confirmation opened.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Passkey-redacted RPC/API endpoint for the destination server.
  public let redactedEndpoint: String
  /// Target task canonical identifier.
  public let torrentID: TorrentID
  /// Passkey-redacted task name.
  public var redactedTaskName: String {
    let name = safetyReport.items.first { $0.id == torrentID }?.redactedName
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let name, !name.isEmpty else { return torrentID.rawValue }
    return name
  }
  /// Whether the user intends to delete remote payload data in addition to removing the task.
  public var deleteLocalData: Bool
  /// Latest safety report evaluated for this removal target and effect.
  public var safetyReport: TransferActionSafetyReport
  /// True while re-running safety/collision checks (e.g. after toggling remote data deletion).
  public var isProbingSafety: Bool
  /// True while executing confirmation re-evaluation and RPC dispatch.
  public var isConfirming: Bool
  /// True when live state changed before dispatch and requires renewed user confirmation.
  public var requiresReconfirmation: Bool

  fileprivate enum Warning: Equatable, Sendable {
    case deletionDisabled
    case incompleteProbe
    case safetySummary
    case reconfirmation
    case custom(String)
  }

  fileprivate var warning: Warning?

  /// Optional redacted status or warning message inside the confirmation sheet.
  public var feedbackMessage: String? {
    get {
      switch warning {
      case .deletionDisabled:
        return L10n.string(
          "Deleting remote data was turned off automatically because H&R or cross-seed safety "
            + "risks were detected."
        )
      case .incompleteProbe:
        return L10n.string(
          "Cross-seed collision verification was incomplete. Deleting remote data is disabled."
        )
      case .safetySummary:
        return safetyReport.summaryExplanation
      case .reconfirmation:
        return L10n.string(
          "Safety conditions changed before removal. Review the updated warning and confirm again."
        )
      case .custom(let message):
        return message
      case nil:
        return nil
      }
    }
    set { warning = newValue.map(Warning.custom) }
  }

  /// True when the Confirm button must be disabled.
  public var isConfirmDisabled: Bool {
    isConfirming
      || safetyReport.isConfirmDisabled(
        deleteLocalData: deleteLocalData,
        isProbingSafety: isProbingSafety
      )
  }

  /// Human-readable description of the exact effect of confirming removal.
  public var effectSummary: String {
    if deleteLocalData {
      return L10n.string("Removes the task and permanently deletes its remote files.")
    }
    return L10n.string("Removes the task from the server and keeps all remote files.")
  }
}

/// Pending confirmation state when pausing an H&R-protected task requires review.
public struct TaskPauseConfirmationState: Equatable, Sendable {
  /// Target server UUID captured when confirmation opened.
  public let serverID: UUID
  /// Redacted server display name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Passkey-redacted RPC/API endpoint for the destination server.
  public let redactedEndpoint: String
  /// Target task canonical identifier.
  public let torrentID: TorrentID
  /// Passkey-redacted task name.
  public var redactedTaskName: String {
    let name = safetyReport.items.first { $0.id == torrentID }?.redactedName
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let name, !name.isEmpty else { return torrentID.rawValue }
    return name
  }
  /// Latest H&R safety report for pausing this task.
  public var safetyReport: TransferActionSafetyReport
  /// True while executing confirmation re-evaluation and RPC dispatch.
  public var isConfirming: Bool
  /// True when live state changed and requires renewed confirmation.
  public var requiresReconfirmation: Bool
}

/// Coordinates single-task inspection, transfer controls, tracker error diagnosis, and safe
/// removal for the mobile app with strict selection/generation binding and `MobileSafetyGuard`
/// integration.
@MainActor
@Observable
public final class RemoteTaskController {
  /// Currently inspected task presentation, or `nil` when closed or missing.
  public private(set) var detail: TaskDetailPresentation?
  /// True while loading full task details (files and trackers) from the backend.
  public private(set) var isLoadingDetail: Bool = false
  /// Redacted error message encountered while loading full task details.
  public private(set) var detailError: String? {
    didSet { detailFailure = nil }
  }
  @ObservationIgnored private var detailFailure: TransmissionRPCError?
  /// Currently executing mutation action, used to prevent duplicate requests.
  public private(set) var pendingAction: TaskControlAction?
  /// Most recent redacted feedback banner for the inspected task.
  public private(set) var feedback: TaskControlFeedback? {
    didSet { feedbackSource = nil }
  }
  private enum FeedbackSource {
    case key(String)
    case ptSafe(PTSafeModeState)
  }
  @ObservationIgnored private var feedbackSource: FeedbackSource?
  /// Active removal confirmation state, when the user is reviewing a removal.
  public private(set) var removalConfirmation: TaskRemovalConfirmationState?
  /// Active pause confirmation state when pausing an H&R-protected task.
  public private(set) var pauseConfirmation: TaskPauseConfirmationState?
  /// True when the inspected task was confirmed removed and the sheet may dismiss.
  public private(set) var didRemoveInspectedTask: Bool = false
  /// Number of mutation RPCs dispatched (exposed for tests and diagnostics).
  public private(set) var dispatchedMutationCount: Int = 0

  /// True while any control action or removal safety probe is currently in flight.
  public var isCommandPending: Bool {
    pendingAction != nil || isPreparingRemoval
  }

  /// True while preparing removal confirmation and running live safety/collision checks.
  public private(set) var isPreparingRemoval: Bool = false

  /// Callback invoked after any mutation completes (or fails due to missing/changed task) to
  /// refresh the parent transfer list.
  @ObservationIgnored public var onAfterMutation: (@MainActor () async -> Void)?
  /// Provides the current `MobileSafetyGuard` (PT Safe Mode & H&R rules) for safety checks.
  @ObservationIgnored public var safetyGuardProvider: @MainActor () -> MobileSafetyGuard

  private let errorDictionary: TrackerErrorDictionary
  private let now: @Sendable () -> Date

  private var activeEpoch: UInt64?
  private var activeServer: ServerProfile?
  private var activeBackend: (any TorrentBackend)?
  private var activeTorrentID: TorrentID?
  private var latestTorrent: Torrent?
  private var sessionGeneration: UInt64 = 0
  private var detailLoadGeneration: UInt64 = 0
  @ObservationIgnored private var detailLoadTask: Task<Void, Never>?
  @ObservationIgnored private var removalProbeTask: Task<Void, Never>?
  private var removalProbeGeneration: UInt64 = 0

  /// Creates a `RemoteTaskController`.
  public init(
    errorDictionary: TrackerErrorDictionary = .shared,
    safetyGuardProvider: @escaping @MainActor () -> MobileSafetyGuard = { MobileSafetyGuard() },
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.errorDictionary = errorDictionary
    self.safetyGuardProvider = safetyGuardProvider
    self.now = now
  }

  deinit {
    detailLoadTask?.cancel()
    removalProbeTask?.cancel()
  }

  /// Opens the inspector for `torrentID` on `server`, showing cached summary data immediately and
  /// fetching full file/tracker metadata from `backend`.
  public func open(
    torrentID: TorrentID,
    initialTorrent: Torrent?,
    server: ServerProfile,
    backend: any TorrentBackend
  ) {
    close()
    activeServer = server
    activeBackend = backend
    activeTorrentID = torrentID
    latestTorrent = initialTorrent
    didRemoveInspectedTask = false
    feedback = nil
    detailError = nil

    if let initialTorrent {
      detail = makeDetail(
        torrent: initialTorrent,
        server: server,
        capabilities: backend.capabilities,
        filesLoaded: !initialTorrent.files.isEmpty
      )
    } else {
      detail = nil
    }

    let expectedGen = sessionGeneration
    detailLoadGeneration &+= 1
    let loadGen = detailLoadGeneration
    detailLoadTask = Task { @MainActor [weak self] in
      _ = await self?.loadDetail(expectedGeneration: expectedGen, loadGeneration: loadGen)
    }
  }

  /// Refreshes full details (including files and tracker stats) for the currently inspected task.
  public func refreshDetail() async {
    guard activeServer != nil, activeBackend != nil, activeTorrentID != nil else { return }
    detailLoadTask?.cancel()
    detailLoadGeneration &+= 1
    let expectedGen = sessionGeneration
    let loadGen = detailLoadGeneration
    await loadDetail(expectedGeneration: expectedGen, loadGeneration: loadGen)
  }

  /// Closes the inspector and invalidates any in-flight detail loads, probes, and confirmations.
  public func close() {
    sessionGeneration &+= 1
    detailLoadGeneration &+= 1
    removalProbeGeneration &+= 1
    detailLoadTask?.cancel()
    detailLoadTask = nil
    removalProbeTask?.cancel()
    removalProbeTask = nil
    activeEpoch = nil
    activeServer = nil
    activeBackend = nil
    activeTorrentID = nil
    latestTorrent = nil
    detail = nil
    detailError = nil
    isLoadingDetail = false
    isPreparingRemoval = false
    removalConfirmation = nil
    pauseConfirmation = nil
    feedback = nil
    pendingAction = nil
    didRemoveInspectedTask = false
  }

  /// Updates displayed H&R evaluation when local H&R settings change while the sheet is open.
  public func refreshPolicyPresentation() {
    guard let torrent = latestTorrent, let server = activeServer, let backend = activeBackend else {
      return
    }
    detail = makeDetail(
      torrent: torrent,
      server: server,
      capabilities: backend.capabilities,
      filesLoaded: detail?.filesLoaded ?? !torrent.files.isEmpty
    )
  }

  /// Re-localizes the currently inspected task presentation for the active `L10n.currentLocale`.
  public func refreshLocalization() {
    refreshPolicyPresentation()
    if let detailFailure, let server = activeServer {
      setDetailError(detailFailure, server: server)
    }
    switch feedbackSource {
    case .key(let key):
      setLocalizedFeedback(key, isError: feedback?.isError == true)
    case .ptSafe(let state):
      setPTSafeFeedback(state)
    case nil:
      break
    }
  }

  private func setLocalizedFeedback(_ key: String, isError: Bool = false) {
    let message = L10n.string(key)
    feedback = isError ? .failed(message: message) : .succeeded(message: message)
    feedbackSource = .key(key)
  }

  private func setPTSafeFeedback(_ state: PTSafeModeState) {
    let explanation = PTSafeModeAssessment.explanation(for: state)
    feedback = .failed(message: SensitiveTextRedactor.redactTrackerMessage(explanation))
    feedbackSource = .ptSafe(state)
  }

  /// Preserve the original safety decision without retaining the report or repeating the RPC.
  private func setResumeFailure(_ report: TransferActionSafetyReport, fallback: String) {
    if case .ptSafeModeNotVerified(let assessment) = report.blockedItems.first?.restrictions.first {
      setPTSafeFeedback(assessment.state)
    } else {
      feedback = .failed(message: fallback)
    }
  }

  /// Clears the transient feedback banner.
  public func clearFeedback() {
    feedback = nil
  }

  /// Validates that the inspected selection still matches `expectedTorrentID` and
  /// `expectedServerID` before performing any action.
  private func validateSelection(
    expectedTorrentID: TorrentID?,
    expectedServerID: UUID?
  ) -> (torrentID: TorrentID, server: ServerProfile, backend: any TorrentBackend)? {
    guard let torrentID = activeTorrentID,
      let server = activeServer,
      let backend = activeBackend
    else {
      return nil
    }
    // Reject reusable numeric IDs and daemon selectors that could target several tasks.
    guard torrentID.isCanonicalInfoHash else {
      setLocalizedFeedback("The selected task changed. Action was cancelled safely.", isError: true)
      return nil
    }
    if let expectedTorrentID, expectedTorrentID != torrentID {
      setLocalizedFeedback("The selected task changed. Action was cancelled safely.", isError: true)
      return nil
    }
    if let expectedServerID, expectedServerID != server.id {
      setLocalizedFeedback("The active server changed. Action was cancelled safely.", isError: true)
      return nil
    }
    return (torrentID, server, backend)
  }

  private func matchesSelection(_ snapshot: BackendProfileSnapshot, generation: UInt64) -> Bool {
    guard generation == sessionGeneration, snapshot.profile == activeServer,
      activeEpoch == nil || activeEpoch == snapshot.epoch
    else { return false }
    activeEpoch = snapshot.epoch
    return true
  }

  private func boundSafetyGuard(removalGeneration: UInt64? = nil) -> MobileSafetyGuard {
    var engine = safetyGuardProvider()
    let generation = sessionGeneration
    let policy = engine.hitAndRunPolicy
    let safeMode = engine.ptSafeModeEnabled
    engine.selectionIsCurrent = { [weak self] snapshot in
      guard let self, self.matchesSelection(snapshot, generation: generation) else { return false }
      if let removalGeneration, self.removalProbeGeneration != removalGeneration { return false }
      let current = self.safetyGuardProvider()
      return current.hitAndRunPolicy == policy && current.ptSafeModeEnabled == safeMode
    }
    return engine
  }

  // MARK: - Pause / Resume / Reannounce

  /// Pauses the inspected task, prompting for confirmation if H&R protection applies.
  public func pause(
    expectedTorrentID: TorrentID? = nil,
    expectedServerID: UUID? = nil
  ) async {
    guard pendingAction == nil else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: expectedTorrentID,
        expectedServerID: expectedServerID
      )
    else {
      return
    }
    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    isPreparingRemoval = false
    let expectedGen = sessionGeneration
    pendingAction = .pause
    feedback = nil
    defer {
      if expectedGen == sessionGeneration {
        pendingAction = nil
      }
    }

    let guardEngine = boundSafetyGuard()
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [context.torrentID],
      action: .pause,
      entryPoint: .singleTaskAction,
      using: context.backend,
      now: now()
    )
    guard expectedGen == sessionGeneration else { return }

    if let blocked = report.blockedItems.first {
      feedback = .failed(message: blocked.explanation)
      await refreshAfterMutation(expectedGeneration: expectedGen)
      return
    }
    if !report.alreadySatisfiedItems.isEmpty {
      setLocalizedFeedback("Task is already paused.")
      await refreshAfterMutation(expectedGeneration: expectedGen)
      return
    }
    if !report.restrictedItems.isEmpty {
      pauseConfirmation = TaskPauseConfirmationState(
        serverID: context.server.id,
        serverName: report.serverName,
        engine: context.server.engine,
        redactedEndpoint: context.server.redactedRPCEndpoint,
        torrentID: context.torrentID,
        safetyReport: report,
        isConfirming: false,
        requiresReconfirmation: false
      )
      return
    }

    await executePause(
      context: context,
      guardEngine: guardEngine,
      confirmedReport: report,
      expectedGeneration: expectedGen
    )
  }

  /// Dismisses a pending H&R-protected pause confirmation without sending any RPC.
  public func cancelPause() {
    pauseConfirmation = nil
  }

  /// Re-evaluates H&R rules and executes a confirmed pause for an H&R-protected task.
  public func confirmPause(
    _ capturedConfirmation: TaskPauseConfirmationState? = nil
  ) async {
    guard pendingAction == nil,
      var confirmation = capturedConfirmation ?? pauseConfirmation
    else {
      return
    }
    guard
      let context = validateSelection(
        expectedTorrentID: confirmation.torrentID,
        expectedServerID: confirmation.serverID
      )
    else {
      pauseConfirmation = nil
      return
    }
    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    isPreparingRemoval = false
    let expectedGen = sessionGeneration
    pendingAction = .pause
    confirmation.isConfirming = true
    pauseConfirmation = confirmation
    feedback = nil
    defer {
      if expectedGen == sessionGeneration {
        pendingAction = nil
      }
    }

    let guardEngine = boundSafetyGuard()
    await executePause(
      context: context,
      guardEngine: guardEngine,
      confirmedReport: confirmation.safetyReport,
      expectedGeneration: expectedGen
    )
  }

  private func executePause(
    context: (torrentID: TorrentID, server: ServerProfile, backend: any TorrentBackend),
    guardEngine: MobileSafetyGuard,
    confirmedReport: TransferActionSafetyReport,
    expectedGeneration: UInt64
  ) async {
    do {
      let outcome = try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [context.torrentID],
        action: .pause,
        entryPoint: .singleTaskAction,
        using: context.backend,
        confirmedReport: confirmedReport,
        now: now()
      )
      guard expectedGeneration == sessionGeneration else { return }
      switch outcome {
      case .executed:
        dispatchedMutationCount += 1
        pauseConfirmation = nil
        setLocalizedFeedback("Task paused.")
      case .noOp:
        pauseConfirmation = nil
        setLocalizedFeedback("Task is already paused.")
      case .blocked(let freshReport):
        pauseConfirmation = nil
        feedback = .failed(message: freshReport.summaryExplanation)
      case .needsReconfirmation(let freshReport):
        pauseConfirmation = TaskPauseConfirmationState(
          serverID: context.server.id,
          serverName: freshReport.serverName,
          engine: context.server.engine,
          redactedEndpoint: context.server.redactedRPCEndpoint,
          torrentID: context.torrentID,
          safetyReport: freshReport,
          isConfirming: false,
          requiresReconfirmation: true
        )
        return
      }
      await refreshAfterMutation(expectedGeneration: expectedGeneration)
    } catch {
      guard expectedGeneration == sessionGeneration else { return }
      pauseConfirmation = nil
      feedback = .failed(
        message: SensitiveTextRedactor.redactTrackerMessage(
          SafetyRedactor.redactError(error, secrets: [context.server.password])
        )
      )
      await refreshAfterMutation(expectedGeneration: expectedGeneration)
    }
  }

  /// Resumes the inspected task after verifying PT Safe Mode via `MobileSafetyGuard`.
  public func resume(
    expectedTorrentID: TorrentID? = nil,
    expectedServerID: UUID? = nil
  ) async {
    guard pendingAction == nil else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: expectedTorrentID,
        expectedServerID: expectedServerID
      )
    else {
      return
    }
    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    isPreparingRemoval = false
    let expectedGen = sessionGeneration
    pendingAction = .resume
    feedback = nil
    defer {
      if expectedGen == sessionGeneration {
        pendingAction = nil
      }
    }

    let guardEngine = boundSafetyGuard()
    let report = await guardEngine.prepareTransferAction(
      targetIDs: [context.torrentID],
      action: .resume,
      entryPoint: .singleTaskAction,
      using: context.backend,
      now: now()
    )
    guard expectedGen == sessionGeneration else { return }

    if let blocked = report.blockedItems.first {
      setResumeFailure(report, fallback: blocked.explanation)
      await refreshAfterMutation(expectedGeneration: expectedGen)
      return
    }

    do {
      let outcome = try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [context.torrentID],
        action: .resume,
        entryPoint: .singleTaskAction,
        using: context.backend,
        confirmedReport: report,
        now: now()
      )
      guard expectedGen == sessionGeneration else { return }
      switch outcome {
      case .executed:
        dispatchedMutationCount += 1
        setLocalizedFeedback("Task resumed.")
      case .noOp:
        setLocalizedFeedback("Task is already active.")
      case .blocked(let freshReport), .needsReconfirmation(let freshReport):
        setResumeFailure(freshReport, fallback: freshReport.summaryExplanation)
      }
      await refreshAfterMutation(expectedGeneration: expectedGen)
    } catch {
      guard expectedGen == sessionGeneration else { return }
      feedback = .failed(
        message: SensitiveTextRedactor.redactTrackerMessage(
          SafetyRedactor.redactError(error, secrets: [context.server.password])
        )
      )
      await refreshAfterMutation(expectedGeneration: expectedGen)
    }
  }

  /// Requests an immediate tracker reannounce when supported by the active backend.
  public func reannounce(
    expectedTorrentID: TorrentID? = nil,
    expectedServerID: UUID? = nil
  ) async {
    guard pendingAction == nil else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: expectedTorrentID,
        expectedServerID: expectedServerID
      )
    else {
      return
    }

    guard context.backend.capabilities.supportsReannounce else {
      setLocalizedFeedback("This server does not support manual reannounce.", isError: true)
      return
    }

    if let currentDetail = detail, !currentDetail.canReannounce {
      feedback = .failed(
        message: currentDetail.reannounceUnavailableReason
          ?? L10n.string("Reannounce is unavailable for this task.")
      )
      return
    }

    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    isPreparingRemoval = false
    let expectedGen = sessionGeneration
    pendingAction = .reannounce
    feedback = nil
    defer {
      if expectedGen == sessionGeneration {
        pendingAction = nil
      }
    }

    // An external client may have paused or removed the task since the last load.
    detailLoadTask?.cancel()
    detailLoadGeneration &+= 1
    let preflight = detailLoadGeneration
    let loaded = await loadDetail(
      expectedGeneration: expectedGen, loadGeneration: preflight, refreshListIfMissing: true)
    guard expectedGen == sessionGeneration else { return }
    guard loaded, preflight == detailLoadGeneration, detail?.canReannounce == true,
      detailError == nil
    else {
      feedback = .failed(
        message: detailError ?? detail?.reannounceUnavailableReason
          ?? L10n.string("Reannounce is unavailable for this task.")
      )
      return
    }
    let snapshot = await context.backend.profileSnapshot
    guard matchesSelection(snapshot, generation: expectedGen) else {
      if expectedGen == sessionGeneration {
        setLocalizedFeedback(
          "The active server changed. Action was cancelled safely.", isError: true)
      }
      return
    }
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(context.backend)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )

    do {
      guard !Task.isCancelled, expectedGen == sessionGeneration,
        preflight == detailLoadGeneration,
        activeTorrentID == context.torrentID,
        activeServer?.id == context.server.id
      else {
        return
      }
      let check: @Sendable () async -> Bool = { @MainActor [weak self] in
        guard let self else { return false }
        return self.sessionGeneration == expectedGen && self.detailLoadGeneration == preflight
      }
      try await BackendProfileBinding.$submissionAllowed.withValue(check) {
        try await Self.reannounceBound(
          backend: context.backend,
          torrentID: context.torrentID,
          binding: binding
        )
      }
      guard expectedGen == sessionGeneration else { return }
      dispatchedMutationCount += 1
      setLocalizedFeedback("Reannounce requested.")
      await refreshAfterMutation(expectedGeneration: expectedGen)
    } catch {
      guard expectedGen == sessionGeneration else { return }
      feedback = .failed(
        message: SensitiveTextRedactor.redactTrackerMessage(
          SafetyRedactor.redactError(error, secrets: [context.server.password])
        )
      )
      await refreshAfterMutation(expectedGeneration: expectedGen)
    }
  }

  // MARK: - Removal with Pre-Dispatch H&R & Collision Safety

  /// Prepares removal confirmation for the inspected task, clearly distinguishing removing the task
  /// from deleting remote data.
  public func prepareRemoval(
    deleteLocalData: Bool = false,
    expectedTorrentID: TorrentID? = nil,
    expectedServerID: UUID? = nil
  ) async {
    guard pendingAction == nil else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: expectedTorrentID,
        expectedServerID: expectedServerID
      )
    else {
      return
    }

    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    let probeGen = removalProbeGeneration
    let expectedGen = sessionGeneration
    isPreparingRemoval = true
    let guardEngine = boundSafetyGuard()

    let task = Task { @MainActor [weak self] in
      defer {
        if let self,
          expectedGen == self.sessionGeneration,
          probeGen == self.removalProbeGeneration
        {
          self.isPreparingRemoval = false
        }
      }
      let initialReport = await guardEngine.prepareTransferAction(
        targetIDs: [context.torrentID],
        action: .remove(deleteLocalData: deleteLocalData),
        entryPoint: .singleTaskAction,
        using: context.backend,
        now: self?.now() ?? Date()
      )
      guard let self,
        !Task.isCancelled,
        expectedGen == self.sessionGeneration,
        probeGen == self.removalProbeGeneration,
        self.pendingAction == nil,
        self.activeTorrentID == context.torrentID,
        self.activeServer?.id == context.server.id
      else {
        return
      }

      var effectiveDeleteLocalData = deleteLocalData
      var report = initialReport
      var warning: TaskRemovalConfirmationState.Warning?

      if deleteLocalData && initialReport.shouldAutoDisableDeleteLocalData {
        effectiveDeleteLocalData = false
        warning = .deletionDisabled
        report = await guardEngine.prepareTransferAction(
          targetIDs: [context.torrentID],
          action: .remove(deleteLocalData: false),
          entryPoint: .singleTaskAction,
          using: context.backend,
          now: self.now()
        )
        guard !Task.isCancelled,
          expectedGen == self.sessionGeneration,
          probeGen == self.removalProbeGeneration,
          self.pendingAction == nil,
          self.activeTorrentID == context.torrentID,
          self.activeServer?.id == context.server.id
        else {
          return
        }
      }

      if self.clearMissingRemovalTarget(report) {
        await self.onAfterMutation?()
        return
      }
      self.removalConfirmation = TaskRemovalConfirmationState(
        serverID: context.server.id,
        serverName: report.serverName,
        engine: context.server.engine,
        redactedEndpoint: context.server.redactedRPCEndpoint,
        torrentID: context.torrentID,
        deleteLocalData: effectiveDeleteLocalData,
        safetyReport: report,
        isProbingSafety: false,
        isConfirming: false,
        requiresReconfirmation: false,
        warning: warning
      )
    }
    removalProbeTask = task
    await task.value
  }

  /// Updates whether removal should also delete remote data and re-runs live safety/collision
  /// checks for the newly selected effect.
  public func setRemovalDeleteLocalData(_ enabled: Bool) {
    Task { @MainActor [weak self] in
      await self?.updateRemovalDeleteLocalData(enabled)
    }
  }

  /// Async variant of `setRemovalDeleteLocalData(_:)` that awaits the live safety re-evaluation.
  public func updateRemovalDeleteLocalData(_ enabled: Bool) async {
    guard var confirmation = removalConfirmation, !confirmation.isConfirming else { return }
    guard confirmation.deleteLocalData != enabled else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: confirmation.torrentID,
        expectedServerID: confirmation.serverID
      )
    else {
      removalConfirmation = nil
      return
    }

    removalProbeTask?.cancel()
    removalProbeGeneration &+= 1
    let probeGen = removalProbeGeneration
    let expectedGen = sessionGeneration

    confirmation.deleteLocalData = enabled
    confirmation.isProbingSafety = true
    confirmation.requiresReconfirmation = false
    confirmation.feedbackMessage = nil
    removalConfirmation = confirmation

    let guardEngine = boundSafetyGuard()
    let task = Task { @MainActor [weak self] in
      let freshReport = await guardEngine.prepareTransferAction(
        targetIDs: [context.torrentID],
        action: .remove(deleteLocalData: enabled),
        entryPoint: .singleTaskAction,
        using: context.backend,
        now: self?.now() ?? Date()
      )
      guard let self,
        expectedGen == self.sessionGeneration,
        probeGen == self.removalProbeGeneration,
        var updated = self.removalConfirmation,
        updated.torrentID == context.torrentID,
        updated.deleteLocalData == enabled
      else {
        return
      }
      if self.clearMissingRemovalTarget(freshReport) {
        await self.onAfterMutation?()
        return
      }
      updated.safetyReport = freshReport
      updated.isProbingSafety = false
      if enabled && freshReport.collisionProbeDidFail {
        updated.warning = .incompleteProbe
      }
      self.removalConfirmation = updated
    }
    removalProbeTask = task
    await task.value
  }

  /// Cancels any pending removal confirmation with zero destructive RPCs dispatched.
  public func cancelRemoval() {
    removalProbeGeneration &+= 1
    removalProbeTask?.cancel()
    removalProbeTask = nil
    isPreparingRemoval = false
    removalConfirmation = nil
  }

  /// Re-evaluates H&R rules and cross-seed collisions immediately before dispatching removal.
  public func confirmRemoval() async {
    guard pendingAction == nil, var confirmation = removalConfirmation else { return }
    guard !confirmation.isConfirmDisabled else { return }
    guard
      let context = validateSelection(
        expectedTorrentID: confirmation.torrentID,
        expectedServerID: confirmation.serverID
      )
    else {
      removalConfirmation = nil
      return
    }

    let expectedGen = sessionGeneration
    let deleteLocalData = confirmation.deleteLocalData
    let confirmedReport = confirmation.safetyReport

    pendingAction = .remove(deleteLocalData: deleteLocalData)
    confirmation.isConfirming = true
    confirmation.requiresReconfirmation = false
    confirmation.feedbackMessage = nil
    removalConfirmation = confirmation
    feedback = nil

    defer {
      if expectedGen == sessionGeneration {
        pendingAction = nil
      }
    }

    let confirmationGeneration = removalProbeGeneration
    let guardEngine = boundSafetyGuard(removalGeneration: confirmationGeneration)
    do {
      let outcome = try await guardEngine.executeConfirmedTransferAction(
        targetIDs: [context.torrentID],
        action: .remove(deleteLocalData: deleteLocalData),
        entryPoint: .singleTaskAction,
        using: context.backend,
        confirmedReport: confirmedReport,
        now: now()
      )
      guard expectedGen == sessionGeneration else { return }

      switch outcome {
      case .executed:
        dispatchedMutationCount += 1
        removalConfirmation = nil
        didRemoveInspectedTask = true
        setLocalizedFeedback(
          deleteLocalData ? "Task and remote data removed." : "Task removed. Remote data was kept."
        )
        await onAfterMutation?()

      case .noOp:
        removalConfirmation = nil
        latestTorrent = nil
        detail = nil
        detailError = L10n.string("This task is no longer available on the server.")
        setLocalizedFeedback("Task was already removed.")
        await onAfterMutation?()

      case .blocked(let freshReport):
        guard confirmationGeneration == removalProbeGeneration else { return }
        confirmation.isConfirming = false
        confirmation.safetyReport = freshReport
        confirmation.warning = .safetySummary
        if !clearMissingRemovalTarget(freshReport) {
          removalConfirmation = confirmation
        }
        feedback = .failed(message: freshReport.summaryExplanation)
        await onAfterMutation?()

      case .needsReconfirmation(let freshReport):
        guard confirmationGeneration == removalProbeGeneration else { return }
        confirmation.isConfirming = false
        confirmation.safetyReport = freshReport
        confirmation.requiresReconfirmation = true
        confirmation.warning = .reconfirmation
        removalConfirmation = confirmation
      }
    } catch {
      guard expectedGen == sessionGeneration, confirmationGeneration == removalProbeGeneration
      else { return }
      let redacted = SensitiveTextRedactor.redactTrackerMessage(
        SafetyRedactor.redactError(error, secrets: [context.server.password])
      )
      // A lost reply does not establish whether the daemon applied the removal.
      removalConfirmation = nil
      feedback = .failed(message: redacted)
      await refreshAfterMutation(expectedGeneration: expectedGen)
    }
  }

  private func clearMissingRemovalTarget(_ report: TransferActionSafetyReport) -> Bool {
    guard report.blockedItems.contains(where: { $0.restrictions.contains(.taskMissing) })
    else { return false }
    detailLoadGeneration &+= 1
    detailLoadTask?.cancel()
    isLoadingDetail = false
    latestTorrent = nil
    detail = nil
    detailError = L10n.string("This task is no longer available on the server.")
    removalConfirmation = nil
    return true
  }

  // MARK: - Detail Loading

  @discardableResult
  private func loadDetail(
    expectedGeneration: UInt64, loadGeneration: UInt64, refreshListIfMissing: Bool = false
  ) async -> Bool {
    guard let torrentID = activeTorrentID,
      let server = activeServer,
      let backend = activeBackend
    else {
      return false
    }

    isLoadingDetail = true
    detailError = nil
    defer {
      if expectedGeneration == sessionGeneration && loadGeneration == detailLoadGeneration {
        isLoadingDetail = false
      }
    }

    let snapshot = await backend.profileSnapshot
    guard expectedGeneration == sessionGeneration, loadGeneration == detailLoadGeneration else {
      return false
    }
    guard matchesSelection(snapshot, generation: expectedGeneration) else {
      detailError = L10n.string("The active server changed. Action was cancelled safely.")
      return false
    }
    let binding = BackendProfileBinding(
      backendID: UInt(bitPattern: ObjectIdentifier(backend)),
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )

    do {
      let fetched = try await Self.fetchDetailBound(
        backend: backend,
        torrentID: torrentID,
        binding: binding
      )
      guard expectedGeneration == sessionGeneration && loadGeneration == detailLoadGeneration
      else {
        return false
      }
      guard let torrent = fetched.first(where: { $0.id == torrentID }) else {
        latestTorrent = nil
        detail = nil
        detailError = L10n.string("This task is no longer available on the server.")
        if refreshListIfMissing { await onAfterMutation?() }
        return false
      }
      latestTorrent = torrent
      detail = makeDetail(
        torrent: torrent,
        server: server,
        capabilities: backend.capabilities,
        filesLoaded: true
      )
      detailError = nil
      return true
    } catch is CancellationError {
      return false
    } catch let urlError as URLError where urlError.code == .cancelled {
      return false
    } catch {
      guard expectedGeneration == sessionGeneration && loadGeneration == detailLoadGeneration
      else {
        return false
      }
      setDetailError(error, server: server)
      return false
    }
  }

  private func setDetailError(_ error: Error, server: ServerProfile) {
    detailError = SensitiveTextRedactor.redactTrackerMessage(
      SafetyRedactor.redactError(error, secrets: [server.password])
    )
    // Only retain payload-free categories. Other errors may contain private response data.
    guard let rpcError = error as? TransmissionRPCError else { return }
    switch rpcError {
    case .unauthorized, .forbidden, .missingSessionID, .profileChanged:
      detailFailure = rpcError
    default:
      break
    }
  }

  private nonisolated static func reannounceBound(
    backend: any TorrentBackend,
    torrentID: TorrentID,
    binding: BackendProfileBinding
  ) async throws {
    try await BackendProfileBinding.withBinding(binding) {
      try await backend.reannounceTorrents(ids: [torrentID])
    }
  }

  private nonisolated static func fetchDetailBound(
    backend: any TorrentBackend,
    torrentID: TorrentID,
    binding: BackendProfileBinding
  ) async throws -> [Torrent] {
    try await BackendProfileBinding.withBinding(binding) {
      if let qb = backend as? QBittorrentBackend {
        return try await qb.fetchInspectorTorrents(
          ids: [torrentID],
          includeFiles: true,
          includeFileStats: true,
          includePeers: false,
          includePieces: false,
          forceRefresh: true
        ).torrents
      }
      return try await backend.getTorrents(
        ids: [torrentID],
        includeFiles: true,
        includeFileStats: true,
        includePeers: false,
        includePieces: false
      )
    }
  }

  private func refreshAfterMutation(expectedGeneration: UInt64) async {
    await onAfterMutation?()
    guard expectedGeneration == sessionGeneration, !didRemoveInspectedTask else { return }
    detailLoadTask?.cancel()
    detailLoadGeneration &+= 1
    let loadGen = detailLoadGeneration
    await loadDetail(expectedGeneration: expectedGeneration, loadGeneration: loadGen)
  }

  private func makeDetail(
    torrent: Torrent,
    server: ServerProfile,
    capabilities: BackendCapabilities,
    filesLoaded: Bool
  ) -> TaskDetailPresentation {
    let policy = safetyGuardProvider().hitAndRunPolicy
    return TaskDetailPresentation(
      torrent: torrent,
      serverID: server.id,
      serverName: server.name,
      engine: server.engine,
      redactedEndpoint: server.redactedRPCEndpoint,
      capabilities: capabilities,
      hitAndRunPolicy: policy,
      errorDictionary: errorDictionary,
      filesLoaded: filesLoaded,
      secrets: [server.password]
    )
  }
}
