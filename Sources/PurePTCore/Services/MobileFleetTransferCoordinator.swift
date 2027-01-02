import Foundation
import Observation

/// Canonical server-scoped identifier preventing task ID collisions across multiple servers.
public struct ScopedTorrentID: Hashable, Codable, Sendable, Identifiable {
  /// Server profile ID owning this task.
  public let serverID: UUID
  /// Canonical torrent identifier within that server.
  public let torrentID: TorrentID

  /// Stable composite identifier string combining server UUID and torrent identity key.
  public var id: String {
    "\(serverID.uuidString)::\(torrentID.stableIdentityKey)"
  }

  /// Creates a server-scoped torrent identifier.
  public init(serverID: UUID, torrentID: TorrentID) {
    self.serverID = serverID
    self.torrentID = torrentID
  }
}

/// Active browsing scope on iPhone and iPad.
public enum MobileTransferScope: Equatable, Hashable, Sendable {
  /// Displays and acts on a single configured server.
  case singleServer(UUID)
  /// Displays a combined transfer list across all saved Pro servers.
  case combined
}

/// Per-server health, freshness, and redacted status displayed in the combined transfer view.
public struct CombinedServerState: Identifiable, Equatable, Sendable {
  /// Server profile UUID.
  public let id: UUID
  /// Redacted server display name.
  public let profileName: String
  /// Redacted RPC/API endpoint string.
  public let redactedEndpoint: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Current fleet health status.
  public let health: FleetHealthStatus
  /// True when the latest poll succeeded.
  public let isConnected: Bool
  /// True when displayed data for this server is offline, failed, or aged past the threshold.
  public let isStale: Bool
  /// Freshness classification for this server's snapshot.
  public let freshnessState: TransferFreshnessState
  /// Latest known download speed in bytes per second.
  public let downloadSpeed: Int64
  /// Latest known upload speed in bytes per second.
  public let uploadSpeed: Int64
  /// Active transfer count from the latest successful snapshot.
  public let activeTorrentCount: Int
  /// Total transfer count from the latest successful snapshot.
  public let totalTorrentCount: Int
  /// Transfer count reporting errors from the latest successful snapshot.
  public let errorTorrentCount: Int
  /// Whether PT Safe Mode is verified (`nil` when unknown or offline).
  public let isPTSafe: Bool?
  /// Unsafe peer discovery protocols reported by the daemon.
  public let unsafeProtocols: [String]
  /// Redacted error message from the last failed poll, if any.
  public let lastErrorMessage: String?
  /// Redacted local Keychain credential warning, if credentials could not be read.
  public let credentialLoadWarning: String?
  /// Timestamp of the last successful poll for this server.
  public let lastUpdatedAt: Date?
  /// True while a refresh request for this server is in flight.
  public let isPolling: Bool
  /// True when the latest connected snapshot included an error-filter tracker inspection.
  public let didInspectTrackersForErrors: Bool
  /// True when the latest error-filter tracker inspection failed on one or more torrents.
  public let hasIncompleteTrackerInspection: Bool
  /// Deterministic token representing endpoint and auth identity.
  public let fleetConnectionToken: String

  /// True when this server has a readable credential and can be polled.
  public var canPoll: Bool {
    credentialLoadWarning == nil
  }

  /// Creates a `CombinedServerState`.
  public init(
    id: UUID,
    profileName: String,
    redactedEndpoint: String,
    engine: EngineKind,
    health: FleetHealthStatus,
    isConnected: Bool,
    isStale: Bool,
    freshnessState: TransferFreshnessState,
    downloadSpeed: Int64,
    uploadSpeed: Int64,
    activeTorrentCount: Int,
    totalTorrentCount: Int,
    errorTorrentCount: Int,
    isPTSafe: Bool?,
    unsafeProtocols: [String] = [],
    lastErrorMessage: String? = nil,
    credentialLoadWarning: String? = nil,
    lastUpdatedAt: Date? = nil,
    isPolling: Bool = false,
    didInspectTrackersForErrors: Bool = false,
    hasIncompleteTrackerInspection: Bool = false,
    fleetConnectionToken: String = ""
  ) {
    self.id = id
    self.profileName = SensitiveTextRedactor.redactSensitiveText(profileName)
    self.redactedEndpoint = SensitiveTextRedactor.redactSensitiveText(redactedEndpoint)
    self.engine = engine
    self.health = health
    self.isConnected = isConnected
    self.isStale = isStale
    self.freshnessState = freshnessState
    self.downloadSpeed = max(0, downloadSpeed)
    self.uploadSpeed = max(0, uploadSpeed)
    self.activeTorrentCount = max(0, activeTorrentCount)
    self.totalTorrentCount = max(0, totalTorrentCount)
    self.errorTorrentCount = max(0, errorTorrentCount)
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols
    self.lastErrorMessage = lastErrorMessage.map {
      SensitiveTextRedactor.redactSensitiveText($0)
    }
    self.credentialLoadWarning = credentialLoadWarning.map {
      SensitiveTextRedactor.redactSensitiveText($0)
    }
    self.lastUpdatedAt = lastUpdatedAt
    self.isPolling = isPolling
    self.didInspectTrackersForErrors = didInspectTrackersForErrors
    self.hasIncompleteTrackerInspection = hasIncompleteTrackerInspection
    self.fleetConnectionToken = fleetConnectionToken
  }
}

/// Preformatted, server-scoped row displayed in the combined transfer list.
public struct CombinedTransferRowPresentation: Identifiable, Equatable, Sendable {
  /// Stable composite identifier string, disambiguated for same-server duplicate hashes.
  public var id: String { rowID }
  /// Disambiguated display row identifier used for SwiftUI identity and selection.
  public let rowID: String
  /// True when the owning server reports multiple entries sharing this `torrentID`.
  public let isIdentityAmbiguous: Bool
  /// Server-scoped canonical identifier.
  public let scopedID: ScopedTorrentID
  /// Owning server profile UUID.
  public let serverID: UUID
  /// Redacted owning server display name.
  public let serverName: String
  /// Owning daemon engine kind.
  public let engine: EngineKind
  /// Current health state of the owning server.
  public let serverHealth: FleetHealthStatus
  /// True when the owning server is offline, failed, or stale.
  public let isServerStale: Bool
  /// Canonical torrent identifier within the owning server.
  public let torrentID: TorrentID
  /// Passkey-redacted display name.
  public let name: String
  /// Current lifecycle status.
  public let status: TorrentStatus
  /// True when the daemon provided a recognized status rather than a fallback.
  public let hasStatusEvidence: Bool
  /// Localized status label.
  public let stateLabel: String
  /// SF Symbol name representing status or error state.
  public let stateSymbolName: String
  /// Completion fraction in `0...1`.
  public let progress: Double
  /// Preformatted completion percentage.
  public let progressText: String
  /// Preformatted payload size.
  public let sizeText: String
  /// Download rate in bytes per second.
  public let rateDownload: Int64
  /// Upload rate in bytes per second.
  public let rateUpload: Int64
  /// Formatted download rate.
  public let downloadRateText: String
  /// Formatted upload rate.
  public let uploadRateText: String
  /// True when the task reports a local or tracker error.
  public let hasError: Bool
  /// Passkey-redacted error text, if any.
  public let redactedErrorMessage: String?
  /// Primary normalized tracker host, if available.
  public let primaryTrackerHost: String?
  /// Redacted labels.
  public let labels: [String]
  /// Underlying compact fleet summary.
  public let summary: FleetTorrentSummary

  /// Builds a combined row presentation from a fleet torrent summary and server state.
  public init(
    summary: FleetTorrentSummary,
    server: CombinedServerState,
    locale: String = L10n.currentLocale,
    rowID: String? = nil,
    isIdentityAmbiguous: Bool = false
  ) {
    self.init(
      summary: summary,
      serverID: server.id,
      serverName: server.profileName,
      engine: server.engine,
      serverHealth: server.health,
      isServerStale: server.isStale,
      rowID: rowID,
      isIdentityAmbiguous: isIdentityAmbiguous,
      previous: nil,
      locale: locale
    )
  }

  init(
    summary: FleetTorrentSummary,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    serverHealth: FleetHealthStatus,
    isServerStale: Bool,
    rowID: String? = nil,
    isIdentityAmbiguous: Bool = false,
    previous: CombinedTransferRowPresentation?,
    locale: String
  ) {
    let resolvedScopedID = ScopedTorrentID(serverID: serverID, torrentID: summary.id)
    self.scopedID = resolvedScopedID
    self.rowID = rowID ?? resolvedScopedID.id
    self.isIdentityAmbiguous = isIdentityAmbiguous
    self.serverID = serverID
    self.serverName = serverName
    self.engine = engine
    self.serverHealth = serverHealth
    self.isServerStale = isServerStale
    self.torrentID = summary.id
    if let previous,
      previous.summary.name == summary.name,
      previous.summary.hasNameEvidence == summary.hasNameEvidence
    {
      self.name = previous.name
    } else {
      let redactedName = SensitiveTextRedactor.redactTorrentSourceName(
        summary.name,
        isTransferTitle: true
      ).trimmingCharacters(in: .whitespacesAndNewlines)
      self.name =
        (summary.hasNameEvidence && !redactedName.isEmpty)
        ? redactedName
        : L10n.string("Untitled Torrent", locale: locale)
    }
    self.status = summary.status
    self.hasStatusEvidence = summary.hasStatusEvidence
    self.hasError = summary.hasError
    self.redactedErrorMessage = summary.redactedErrorMessage
    if let previous,
      previous.status == summary.status,
      previous.hasStatusEvidence == summary.hasStatusEvidence
    {
      self.stateLabel = previous.stateLabel
    } else {
      self.stateLabel =
        summary.hasStatusEvidence ? summary.status.label(locale: locale) : "—"
    }
    self.stateSymbolName =
      summary.hasError
      ? "exclamationmark.triangle.fill"
      : (summary.hasStatusEvidence ? summary.status.symbolName : "questionmark.circle")
    self.progress = summary.percentDone
    if let previous, previous.progress == summary.percentDone {
      self.progressText = previous.progressText
    } else {
      self.progressText = Formatters.percent(summary.percentDone)
    }
    if let previous, previous.summary.totalSize == summary.totalSize {
      self.sizeText = previous.sizeText
    } else {
      self.sizeText = Formatters.compactBytes(summary.totalSize)
    }
    self.rateDownload = summary.rateDownload
    self.rateUpload = summary.rateUpload
    if let previous, previous.rateDownload == summary.rateDownload {
      self.downloadRateText = previous.downloadRateText
    } else {
      self.downloadRateText = Formatters.compactSpeed(summary.rateDownload)
    }
    if let previous, previous.rateUpload == summary.rateUpload {
      self.uploadRateText = previous.uploadRateText
    } else {
      self.uploadRateText = Formatters.compactSpeed(summary.rateUpload)
    }
    self.primaryTrackerHost = summary.primaryTrackerHost
    self.labels = summary.labels
    self.summary = summary
  }

  func withServerHeader(
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    serverHealth: FleetHealthStatus,
    isServerStale: Bool
  ) -> CombinedTransferRowPresentation {
    CombinedTransferRowPresentation(
      rowID: rowID,
      isIdentityAmbiguous: isIdentityAmbiguous,
      scopedID: scopedID,
      serverID: serverID,
      serverName: serverName,
      engine: engine,
      serverHealth: serverHealth,
      isServerStale: isServerStale,
      torrentID: torrentID,
      name: name,
      status: status,
      hasStatusEvidence: hasStatusEvidence,
      stateLabel: stateLabel,
      stateSymbolName: stateSymbolName,
      progress: progress,
      progressText: progressText,
      sizeText: sizeText,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      downloadRateText: downloadRateText,
      uploadRateText: uploadRateText,
      hasError: hasError,
      redactedErrorMessage: redactedErrorMessage,
      primaryTrackerHost: primaryTrackerHost,
      labels: labels,
      summary: summary
    )
  }

  private init(
    rowID: String,
    isIdentityAmbiguous: Bool,
    scopedID: ScopedTorrentID,
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    serverHealth: FleetHealthStatus,
    isServerStale: Bool,
    torrentID: TorrentID,
    name: String,
    status: TorrentStatus,
    hasStatusEvidence: Bool,
    stateLabel: String,
    stateSymbolName: String,
    progress: Double,
    progressText: String,
    sizeText: String,
    rateDownload: Int64,
    rateUpload: Int64,
    downloadRateText: String,
    uploadRateText: String,
    hasError: Bool,
    redactedErrorMessage: String?,
    primaryTrackerHost: String?,
    labels: [String],
    summary: FleetTorrentSummary
  ) {
    self.rowID = rowID
    self.isIdentityAmbiguous = isIdentityAmbiguous
    self.scopedID = scopedID
    self.serverID = serverID
    self.serverName = serverName
    self.engine = engine
    self.serverHealth = serverHealth
    self.isServerStale = isServerStale
    self.torrentID = torrentID
    self.name = name
    self.status = status
    self.hasStatusEvidence = hasStatusEvidence
    self.stateLabel = stateLabel
    self.stateSymbolName = stateSymbolName
    self.progress = progress
    self.progressText = progressText
    self.sizeText = sizeText
    self.rateDownload = rateDownload
    self.rateUpload = rateUpload
    self.downloadRateText = downloadRateText
    self.uploadRateText = uploadRateText
    self.hasError = hasError
    self.redactedErrorMessage = redactedErrorMessage
    self.primaryTrackerHost = primaryTrackerHost
    self.labels = labels
    self.summary = summary
  }
}

/// Row-ID-based selection state for the combined multi-server transfer list.
public struct CombinedTransferSelection: Equatable, Sendable {
  /// Selected `CombinedTransferRowPresentation.id` values.
  public private(set) var selectedRowIDs: Set<String>

  /// Creates a selection state with the given row identifiers.
  public init(selectedRowIDs: Set<String> = []) {
    self.selectedRowIDs = selectedRowIDs
  }

  /// Number of selected rows.
  public var count: Int { selectedRowIDs.count }

  /// True when no rows are selected.
  public var isEmpty: Bool { selectedRowIDs.isEmpty }

  /// True when `row` is currently selected.
  public func contains(_ row: CombinedTransferRowPresentation) -> Bool {
    selectedRowIDs.contains(row.id)
  }

  /// True when every row in `visibleRows` is selected and `visibleRows` is non-empty.
  public func isAllSelected(in visibleRows: [CombinedTransferRowPresentation]) -> Bool {
    guard !visibleRows.isEmpty else { return false }
    return visibleRows.allSatisfy { selectedRowIDs.contains($0.id) }
  }

  /// Toggles selection for a single row by its disambiguated `id`.
  public mutating func toggle(_ row: CombinedTransferRowPresentation) {
    if selectedRowIDs.contains(row.id) {
      selectedRowIDs.remove(row.id)
    } else {
      selectedRowIDs.insert(row.id)
    }
  }

  /// Selects all visible rows, or clears selection when all visible rows are selected.
  public mutating func toggleSelectAll(in visibleRows: [CombinedTransferRowPresentation]) {
    if isAllSelected(in: visibleRows) {
      selectedRowIDs.removeAll()
    } else {
      selectedRowIDs = Set(visibleRows.map(\.id))
    }
  }

  /// Drops any selected row IDs no longer present in `visibleRows`.
  public mutating func prune(to visibleRows: [CombinedTransferRowPresentation]) {
    guard !selectedRowIDs.isEmpty else { return }
    let valid = Set(visibleRows.map(\.id))
    selectedRowIDs = selectedRowIDs.intersection(valid)
  }

  /// Removes all selected row IDs.
  public mutating func removeAll() {
    selectedRowIDs.removeAll()
  }

  /// Returns selected rows whose identity is unambiguous and safe for batch actions.
  public func actionEligibleRows(
    in visibleRows: [CombinedTransferRowPresentation]
  ) -> [CombinedTransferRowPresentation] {
    visibleRows.filter { selectedRowIDs.contains($0.id) && !$0.isIdentityAmbiguous }
  }

  /// Count of selected rows whose identity is ambiguous on their owning server.
  public func ambiguousSelectedCount(
    in visibleRows: [CombinedTransferRowPresentation]
  ) -> Int {
    visibleRows.reduce(into: 0) { count, row in
      if selectedRowIDs.contains(row.id) && row.isIdentityAmbiguous {
        count += 1
      }
    }
  }
}

/// High-level content state for the combined multi-server transfer browser.
public enum CombinedTransferViewState: Equatable, Sendable {
  /// Coordinator is inactive (single-server mode or Free tier).
  case inactive
  /// No servers are configured.
  case noServers
  /// Initial polls are in flight with no cached results yet.
  case loading
  /// Polls succeeded and all servers reported zero transfers.
  case empty
  /// Cached transfers exist, but active filters or search match none.
  case noResults(totalCount: Int)
  /// One or more filtered transfers are visible.
  case populated
  /// Every server is offline or unavailable with no cached transfers to display.
  case allOffline(message: String)
}

/// Coordinates multi-server combined browsing on top of `FleetMonitor` with strict server identity
/// scoping, offline isolation, stale-result marking, and generation-guarded cancellation.
@MainActor
@Observable
public final class MobileFleetTransferCoordinator {
  /// Default elapsed duration in seconds before an unrefreshed server snapshot is marked stale.
  public nonisolated static let defaultStaleThreshold: TimeInterval = 30.0
  /// Row count at or below which projection runs synchronously on the main actor.
  nonisolated static let defaultSyncProjectionThreshold: Int = 64

  /// Per-server health and freshness states ordered consistently with saved servers.
  public private(set) var serverStates: [CombinedServerState] = []
  /// Saturating aggregate telemetry across all servers.
  public private(set) var aggregateSummary: FleetAggregateSummary = .empty
  /// Filtered, sorted, server-scoped rows ready for rendering.
  public private(set) var visibleRows: [CombinedTransferRowPresentation] = []
  /// Monotonic counter incremented whenever `visibleRows` is updated.
  public private(set) var visibleRowsVersion: UInt64 = 0
  /// Per-filter counts across the currently scoped server(s).
  public private(set) var filterCounts: [TorrentFilter: Int] = [:]
  /// Active status filter.
  public private(set) var activeFilter: TorrentFilter = .all
  /// Optional server filter UUID (`nil` shows all servers).
  public private(set) var serverFilterID: UUID?
  /// Server state for the active single-server filter, or `nil` when showing all servers.
  public var filteredServerState: CombinedServerState? {
    guard let serverFilterID else { return nil }
    return serverStates.first { $0.id == serverFilterID }
  }
  /// Active local search query.
  public private(set) var searchQuery: String = ""
  /// Currently selected server-scoped torrent ID.
  public private(set) var selectedScopedID: ScopedTorrentID?
  /// High-level view state for the combined list.
  public private(set) var viewState: CombinedTransferViewState = .inactive
  /// True while at least one server poll is actively in flight.
  public private(set) var isRefreshing: Bool = false
  /// True when the combined view is currently active.
  public private(set) var isActive: Bool = false
  /// True while enforcing PT Safe Mode on one or more servers.
  public private(set) var enforcingServerIDs: Set<UUID> = []
  /// An accepted poll reported unsafe or unknown session flags, or lost the connection.
  @ObservationIgnored public var onSafetyInvalidated: ((UUID, Date) -> Void)?

  /// Connected servers whose latest PT Safe Mode check reported unsafe protocols.
  public var unsafeServers: [CombinedServerState] {
    serverStates.filter { $0.isConnected && $0.isPTSafe == false }
  }

  /// True when any connected server has `isPTSafe == false`.
  public var hasUnsafeServer: Bool {
    !unsafeServers.isEmpty
  }

  /// Servers currently offline, errored, or carrying a credential load warning.
  public var offlineServers: [CombinedServerState] {
    serverStates.filter { !$0.isConnected && ($0.health == .error || !$0.canPoll) }
  }

  /// Servers whose displayed data is stale due to offline state, errors, or age.
  public var staleServers: [CombinedServerState] {
    serverStates.filter(\.isStale)
  }

  /// True while an automatic error-filter tracker inspection task is in flight.
  public var isInspectingErrors: Bool {
    errorInspectionTask != nil
  }

  /// Scoped connected servers whose latest error-filter tracker inspection was incomplete.
  public var incompleteErrorInspectionServers: [CombinedServerState] {
    guard activeFilter == .errors else { return [] }
    return scopedStatesList(from: serverStates).filter {
      $0.isConnected && $0.hasIncompleteTrackerInspection
    }
  }

  /// True when any scoped server has incomplete tracker coverage for the Errors filter.
  public var hasIncompleteErrorInspection: Bool {
    !incompleteErrorInspectionServers.isEmpty
  }

  private struct ServerRecord {
    var saved: SavedServerState
    var lastSnapshot: FleetServerSnapshot?
    var lastKnownSummaries: [FleetTorrentSummary] = []
    var summariesRevision: UInt64 = 0
    var cachedErrorCount: Int = 0
    var lastSuccessfulUpdatedAt: Date?
    var lastErrorMessage: String?
    var isPolling: Bool = false
    var isStaleByAge: Bool = false
    var didInspectTrackersForErrors: Bool = false
    var hasIncompleteTrackerInspection: Bool = false
    var hasTrackerInspectionBaseline: Bool = false
  }

  private let fleetMonitor: FleetMonitor
  private let staleThreshold: TimeInterval
  private let now: @Sendable () -> Date
  private let projector = CombinedTransferProjector()

  private var scopeGeneration: UInt64 = 0
  private var projectionVersion: UInt64 = 0
  private var committedProjectionVersion: UInt64 = 0
  private var nextSummariesRevision: UInt64 = 0
  private var activeProjectionTask: Task<Void, Never>?
  private var activeProjectionTaskID: UUID?
  private var sceneActivity: TransferSceneActivity = .inactive
  private var orderedServerIDs: [UUID] = []
  private var recordsByID: [UUID: ServerRecord] = [:]
  private var lastAcceptedSequenceByProfile: [UUID: UInt64] = [:]
  private var activeRefreshCount: Int = 0
  private var activeManualRefreshCount: Int = 0
  private var activePollTokensByServer: [UUID: Set<UUID>] = [:]
  private var activeRefreshTaskTokens: [UUID: UUID] = [:]
  private var monitorControlTask: Task<Void, Never>?
  private var activeRefreshTasks: [UUID: Task<Void, Never>] = [:]
  private var errorInspectionTask: Task<Void, Never>?
  private var errorInspectionTaskID: UUID?
  private var initialActivationRefreshTask: Task<Void, Never>?
  private var initialActivationRefreshTaskID: UUID?

  var syncProjectionThreshold: Int = MobileFleetTransferCoordinator.defaultSyncProjectionThreshold
  @ObservationIgnored var projectionDidStartForTesting: (@Sendable (UInt64) async -> Void)?
  @ObservationIgnored private(set) var completedProjectionCountForTesting: Int = 0
  @ObservationIgnored private(set) var lastProjectionWasOffMainThreadForTesting: Bool = false
  @ObservationIgnored private(set) var lastProjectionReusedEntriesForTesting: Int = 0
  @ObservationIgnored private(set) var lastProjectionBuiltEntriesForTesting: Int = 0
  @ObservationIgnored private(set) var lastProjectionSortedServersForTesting: Int = 0

  /// Creates a `MobileFleetTransferCoordinator` backed by `FleetMonitor`.
  public init(
    fleetMonitor: FleetMonitor? = nil,
    backendFactory: (@Sendable (ServerProfile, any RPCTransport) -> any TorrentBackend)? = nil,
    requestTimeout: TimeInterval = FleetMonitor.defaultRequestTimeout,
    staleThreshold: TimeInterval = MobileFleetTransferCoordinator.defaultStaleThreshold,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    if let fleetMonitor {
      self.fleetMonitor = fleetMonitor
    } else if let backendFactory {
      self.fleetMonitor = FleetMonitor(
        requestTimeout: requestTimeout,
        backendFactory: backendFactory
      )
    } else {
      self.fleetMonitor = FleetMonitor(requestTimeout: requestTimeout)
    }
    self.staleThreshold =
      staleThreshold.isFinite && staleThreshold > 0
      ? staleThreshold
      : Self.defaultStaleThreshold
    self.now = now
    self.filterCounts = Self.emptyFilterCounts()
  }

  /// Activates the combined view for `servers` and begins polling when `sceneActivity == .active`.
  public func activate(
    servers: [SavedServerState],
    sceneActivity: TransferSceneActivity
  ) {
    scopeGeneration &+= 1
    let expectedGen = scopeGeneration
    isActive = true
    self.sceneActivity = sceneActivity
    cancelActiveRefreshTasks()
    _ = syncRecords(with: servers)

    let pollableProfiles = pollableProfilesList()
    let shouldRun = sceneActivity == .active && !pollableProfiles.isEmpty
    enqueueMonitorControl { [weak self, fleetMonitor] in
      await fleetMonitor.setOnSnapshotUpdate { [weak self] update in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.applyUpdateIfCurrent(update, expectedGeneration: expectedGen)
        }
      }
      await fleetMonitor.setPausedInBackground(sceneActivity != .active)
      await fleetMonitor.reconcileAll(profiles: pollableProfiles, isRunning: shouldRun)
    }

    rebuildDerivedState()
    initialActivationRefreshTask?.cancel()
    initialActivationRefreshTask = nil
    initialActivationRefreshTaskID = nil
    if shouldRun {
      let taskID = UUID()
      initialActivationRefreshTaskID = taskID
      initialActivationRefreshTask = Task { @MainActor [weak self] in
        defer {
          if let self, self.initialActivationRefreshTaskID == taskID {
            self.initialActivationRefreshTask = nil
            self.initialActivationRefreshTaskID = nil
          }
        }
        guard let self,
          !Task.isCancelled,
          self.scopeGeneration == expectedGen,
          self.isActive
        else {
          return
        }
        await self.performRefreshAll(
          forceSessionFetch: true,
          cancelInitialActivationRefresh: false
        )
      }
    }
  }

  /// Deactivates the combined view, stops all `FleetMonitor` tasks, and drops late responses.
  public func deactivate() {
    scopeGeneration &+= 1
    let clearedGeneration = scopeGeneration
    isActive = false
    initialActivationRefreshTask?.cancel()
    initialActivationRefreshTask = nil
    initialActivationRefreshTaskID = nil
    cancelErrorInspection()
    cancelActiveRefreshTasks()
    cancelActiveProjection()
    activeRefreshCount = 0
    activeManualRefreshCount = 0
    activePollTokensByServer.removeAll()
    for id in orderedServerIDs {
      recordsByID[id]?.isPolling = false
    }
    isRefreshing = false
    selectedScopedID = nil
    enforcingServerIDs.removeAll()

    enqueueMonitorControl { [fleetMonitor, projector] in
      await fleetMonitor.setOnSnapshotUpdate(nil)
      await fleetMonitor.stopAll()
      await projector.clearCaches(throughGeneration: clearedGeneration)
    }

    viewState = .inactive
  }

  /// Updates the list of saved servers while keeping the combined view active.
  ///
  /// Clears cached summaries immediately if a server's endpoint or auth token changes.
  public func updateServers(_ servers: [SavedServerState]) {
    guard isActive else {
      _ = syncRecords(with: servers)
      return
    }
    scopeGeneration &+= 1
    let expectedGen = scopeGeneration
    initialActivationRefreshTask?.cancel()
    initialActivationRefreshTask = nil
    initialActivationRefreshTaskID = nil
    cancelErrorInspection()
    let invalidatedIDs = syncRecords(with: servers)
    if let selectedScopedID,
      !orderedServerIDs.contains(selectedScopedID.serverID)
        || invalidatedIDs.contains(selectedScopedID.serverID)
    {
      self.selectedScopedID = nil
    }
    if !invalidatedIDs.isEmpty {
      let filtered = visibleRows.filter { !invalidatedIDs.contains($0.serverID) }
      if filtered.count != visibleRows.count {
        visibleRows = filtered
        visibleRowsVersion &+= 1
      }
    }

    let activeTokens = activeServerTokensMap()
    let pollableProfiles = pollableProfilesList()
    let shouldRun = sceneActivity == .active && !pollableProfiles.isEmpty
    enqueueMonitorControl { [weak self, fleetMonitor, projector] in
      if !invalidatedIDs.isEmpty {
        await projector.pruneCaches(
          keepingTokens: activeTokens,
          throughGeneration: expectedGen
        )
      }
      await fleetMonitor.setOnSnapshotUpdate { [weak self] update in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.applyUpdateIfCurrent(update, expectedGeneration: expectedGen)
        }
      }
      await fleetMonitor.reconcileAll(profiles: pollableProfiles, isRunning: shouldRun)
    }
    rebuildDerivedState()
    if activeFilter == .errors && sceneActivity == .active {
      scheduleErrorInspectionIfNeeded()
    }
  }

  /// Forwards app foreground/background transitions to `FleetMonitor`.
  public func setSceneActivity(_ activity: TransferSceneActivity) {
    guard sceneActivity != activity else { return }
    sceneActivity = activity
    guard isActive else { return }

    let paused = activity != .active
    if paused {
      cancelErrorInspection()
    }
    let pollableProfiles = pollableProfilesList()
    enqueueMonitorControl { [fleetMonitor] in
      await fleetMonitor.setPausedInBackground(paused)
      if !paused && !pollableProfiles.isEmpty {
        await fleetMonitor.reconcileAll(profiles: pollableProfiles, isRunning: true)
      }
    }

    if !paused && !pollableProfiles.isEmpty {
      let expectedGen = scopeGeneration
      Task { @MainActor [weak self] in
        guard let self, self.scopeGeneration == expectedGen, self.isActive else { return }
        await self.refreshAll(forceSessionFetch: false)
      }
    }
  }

  /// Concurrently refreshes all pollable servers in the combined view.
  public func refreshAll(forceSessionFetch: Bool = true) async {
    await performRefreshAll(
      forceSessionFetch: forceSessionFetch,
      cancelInitialActivationRefresh: true
    )
  }

  private func performRefreshAll(
    forceSessionFetch: Bool,
    cancelInitialActivationRefresh: Bool
  ) async {
    guard isActive else { return }
    if cancelInitialActivationRefresh {
      initialActivationRefreshTask?.cancel()
      initialActivationRefreshTask = nil
      initialActivationRefreshTaskID = nil
    }
    let expectedGen = scopeGeneration
    let targets = pollableProfilesList()
    guard !targets.isEmpty else {
      rebuildDerivedState()
      return
    }

    let pollToken = UUID()
    let tokensByID = Dictionary(
      uniqueKeysWithValues: targets.map { ($0.id, $0.fleetConnectionToken) }
    )
    activeRefreshCount += 1
    activeManualRefreshCount += 1
    isRefreshing = true
    for profile in targets {
      activePollTokensByServer[profile.id, default: []].insert(pollToken)
      recordsByID[profile.id]?.isPolling = true
    }
    refreshServerStatesOnly(localeID: L10n.currentLocale)

    defer {
      activeRefreshCount = max(0, activeRefreshCount - 1)
      activeManualRefreshCount = max(0, activeManualRefreshCount - 1)
      isRefreshing = activeRefreshCount > 0
      for profile in targets {
        if var tokenSet = activePollTokensByServer[profile.id] {
          tokenSet.remove(pollToken)
          if tokenSet.isEmpty {
            activePollTokensByServer.removeValue(forKey: profile.id)
          } else {
            activePollTokensByServer[profile.id] = tokenSet
          }
        }
        recordsByID[profile.id]?.isPolling =
          !(activePollTokensByServer[profile.id]?.isEmpty ?? true)
      }
      if isActive {
        refreshServerStatesOnly(localeID: L10n.currentLocale)
        if activeManualRefreshCount == 0,
          sceneActivity == .active,
          activeFilter == .errors,
          !uninspectedScopedQBittorrentProfiles().isEmpty
        {
          scheduleErrorInspectionIfNeeded()
        }
      }
    }

    let controlTask = monitorControlTask
    await controlTask?.value
    guard !Task.isCancelled, isActive, scopeGeneration == expectedGen else { return }

    let canceledInspection = errorInspectionTask != nil
    cancelErrorInspection()
    let inspectErrorIDs = activeFilter == .errors ? scopedQBittorrentServerIDs() : []
    let updates = await fleetMonitor.pollAllUpdatesOnce(
      profiles: targets,
      forceSessionFetch: forceSessionFetch,
      inspectErrorProfileIDs: inspectErrorIDs
    )
    guard !Task.isCancelled, isActive, scopeGeneration == expectedGen else { return }
    var didApplyAny = false
    for (id, update) in updates where tokensByID[id] == update.connectionToken {
      if applyUpdateIfCurrent(update, expectedGeneration: expectedGen, scheduleProjection: false) {
        didApplyAny = true
      }
    }
    if didApplyAny {
      rebuildDerivedState()
    } else if canceledInspection || viewState == .loading {
      scheduleOrRunProjection(localeID: L10n.currentLocale)
    }
    await waitForProjection(atLeast: projectionVersion, expectedGeneration: expectedGen)
  }

  /// Refreshes a single server inside the combined view without affecting other servers.
  public func refreshServer(id: UUID, forceSessionFetch: Bool = true) async {
    guard isActive, let record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
      return
    }
    let expectedGen = scopeGeneration
    let targetProfile = record.saved.profile
    let expectedToken = targetProfile.fleetConnectionToken
    let pollToken = UUID()

    activeRefreshTasks[id]?.cancel()
    activeRefreshTaskTokens[id] = pollToken
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      self.activeRefreshCount += 1
      self.isRefreshing = true
      self.activePollTokensByServer[id, default: []].insert(pollToken)
      self.recordsByID[id]?.isPolling = true
      self.refreshServerStatesOnly(localeID: L10n.currentLocale)
      defer {
        if var tokenSet = self.activePollTokensByServer[id] {
          tokenSet.remove(pollToken)
          if tokenSet.isEmpty {
            self.activePollTokensByServer.removeValue(forKey: id)
          } else {
            self.activePollTokensByServer[id] = tokenSet
          }
        }
        self.activeRefreshCount = max(0, self.activeRefreshCount - 1)
        self.isRefreshing = self.activeRefreshCount > 0
        self.recordsByID[id]?.isPolling =
          !(self.activePollTokensByServer[id]?.isEmpty ?? true)
        if self.activeRefreshTaskTokens[id] == pollToken {
          self.activeRefreshTaskTokens.removeValue(forKey: id)
          self.activeRefreshTasks.removeValue(forKey: id)
        }
        if self.isActive {
          self.refreshServerStatesOnly(localeID: L10n.currentLocale)
        }
      }

      let controlTask = self.monitorControlTask
      await controlTask?.value
      guard !Task.isCancelled,
        self.isActive,
        self.scopeGeneration == expectedGen,
        self.recordsByID[id]?.saved.profile.fleetConnectionToken == expectedToken,
        self.recordsByID[id]?.saved.credentialLoadWarning == nil
      else {
        return
      }

      let shouldInspectErrors =
        self.activeFilter == .errors
        && targetProfile.engine == .qbittorrent
        && (self.serverFilterID == nil || self.serverFilterID == id)
      let update = await self.fleetMonitor.pollProfileUpdateOnce(
        targetProfile,
        forceSessionFetch: forceSessionFetch,
        inspectAllErrors: shouldInspectErrors
      )
      guard !Task.isCancelled,
        self.isActive,
        self.scopeGeneration == expectedGen,
        let update,
        update.connectionToken == expectedToken
      else {
        return
      }
      self.applyUpdateIfCurrent(update, expectedGeneration: expectedGen)
      await self.waitForProjection(
        atLeast: self.projectionVersion,
        expectedGeneration: expectedGen
      )
    }
    activeRefreshTasks[id] = task
    await task.value
  }

  /// Enforces PT Safe Mode strictly on `serverID` and refreshes that server's snapshot.
  @discardableResult
  public func enforcePTSafeMode(for serverID: UUID) async -> String? {
    guard isActive, let record = recordsByID[serverID], record.saved.credentialLoadWarning == nil
    else {
      return nil
    }
    let expectedGen = scopeGeneration
    let targetProfile = record.saved.profile
    let expectedToken = targetProfile.fleetConnectionToken

    enforcingServerIDs.insert(serverID)
    defer { enforcingServerIDs.remove(serverID) }

    do {
      _ = try await fleetMonitor.enforcePTSafeMode(for: targetProfile)
      guard isActive,
        scopeGeneration == expectedGen,
        recordsByID[serverID]?.saved.profile.fleetConnectionToken == expectedToken
      else {
        return nil
      }
      await refreshServer(id: serverID, forceSessionFetch: true)
      return nil
    } catch {
      guard isActive,
        scopeGeneration == expectedGen,
        recordsByID[serverID]?.saved.profile.fleetConnectionToken == expectedToken
      else {
        return nil
      }
      return SafetyRedactor.redactError(error, secrets: [targetProfile.password])
    }
  }

  /// Evaluates age-based staleness for all cached server snapshots against `referenceDate`.
  public func evaluateFreshness(referenceDate: Date? = nil) {
    guard isActive else { return }
    let ref = referenceDate ?? now()
    var changed = false
    for id in orderedServerIDs {
      guard var record = recordsByID[id] else { continue }
      let nextStale: Bool
      if let updatedAt = record.lastSuccessfulUpdatedAt {
        nextStale = ref.timeIntervalSince(updatedAt) > staleThreshold
      } else {
        nextStale = false
      }
      if record.isStaleByAge != nextStale {
        record.isStaleByAge = nextStale
        recordsByID[id] = record
        changed = true
      }
    }
    if changed {
      rebuildDerivedState()
    }
  }

  /// Updates the active status filter and recomputes visible rows.
  public func setFilter(_ filter: TorrentFilter) {
    guard activeFilter != filter else { return }
    activeFilter = filter
    if filter == .errors {
      scheduleErrorInspectionIfNeeded()
    } else {
      cancelErrorInspection()
    }
    scheduleOrRunProjection(localeID: L10n.currentLocale)
  }

  /// Filters the combined list to a single server UUID, or `nil` for all servers.
  public func setServerFilter(_ serverID: UUID?) {
    if let serverID, !orderedServerIDs.contains(serverID) { return }
    guard serverFilterID != serverID else { return }
    serverFilterID = serverID
    cancelErrorInspection()
    if activeFilter == .errors {
      scheduleErrorInspectionIfNeeded()
    }
    scheduleOrRunProjection(localeID: L10n.currentLocale)
  }

  /// Updates the local multi-token search query across combined transfers.
  public func setSearchQuery(_ query: String) {
    guard searchQuery != query else { return }
    searchQuery = query
    scheduleOrRunProjection(localeID: L10n.currentLocale)
  }

  /// Resets status filter, server filter, and search query to defaults.
  public func clearFiltersAndSearch() {
    guard activeFilter != .all || serverFilterID != nil || !searchQuery.isEmpty else { return }
    activeFilter = .all
    serverFilterID = nil
    searchQuery = ""
    cancelErrorInspection()
    scheduleOrRunProjection(localeID: L10n.currentLocale)
  }

  /// Records the currently selected server-scoped transfer row.
  public func selectTask(_ scopedID: ScopedTorrentID?) {
    selectedScopedID = scopedID
  }

  /// Re-localizes cached combined rows for the active `L10n.currentLocale`.
  public func refreshLocalization() {
    guard isActive else { return }
    rebuildDerivedState()
  }

  func waitForPendingProjectionForTesting() async {
    await waitForProjection(atLeast: projectionVersion, expectedGeneration: scopeGeneration)
  }

  func cachedServerIDsForTesting() async -> Set<UUID> {
    await monitorControlTask?.value
    return await projector.cachedServerIDs()
  }

  private func cancelActiveProjection() {
    projectionVersion &+= 1
    activeProjectionTask?.cancel()
    activeProjectionTask = nil
    activeProjectionTaskID = nil
  }

  private func waitForProjection(atLeast targetVersion: UInt64, expectedGeneration: UInt64) async {
    while isActive,
      scopeGeneration == expectedGeneration,
      !Task.isCancelled,
      committedProjectionVersion < targetVersion
    {
      guard let task = activeProjectionTask else { break }
      await task.value
    }
  }

  private func enqueueMonitorControl(_ operation: @escaping @Sendable () async -> Void) {
    let previous = monitorControlTask
    monitorControlTask = Task {
      await previous?.value
      await operation()
    }
  }

  private func cancelActiveRefreshTasks() {
    for task in activeRefreshTasks.values {
      task.cancel()
    }
    activeRefreshTasks.removeAll()
    activeRefreshTaskTokens.removeAll()
  }

  private func scopedQBittorrentServerIDs() -> Set<UUID> {
    let ids: [UUID]
    if let serverFilterID {
      ids = orderedServerIDs.contains(serverFilterID) ? [serverFilterID] : []
    } else {
      ids = orderedServerIDs
    }
    var result: Set<UUID> = []
    for id in ids {
      guard let record = recordsByID[id],
        record.saved.credentialLoadWarning == nil,
        record.saved.profile.engine == .qbittorrent
      else {
        continue
      }
      result.insert(id)
    }
    return result
  }

  private func uninspectedScopedQBittorrentProfiles() -> [ServerProfile] {
    scopedQBittorrentServerIDs().compactMap { id in
      guard let record = recordsByID[id],
        record.lastSnapshot?.isConnected == true,
        !record.didInspectTrackersForErrors
      else {
        return nil
      }
      return record.saved.profile
    }
  }

  private func scheduleErrorInspectionIfNeeded() {
    guard isActive, sceneActivity == .active, activeFilter == .errors else { return }
    guard errorInspectionTask == nil else { return }
    let targets = uninspectedScopedQBittorrentProfiles()
    guard !targets.isEmpty else { return }

    let expectedGen = scopeGeneration
    let taskID = UUID()
    let targetIDs = Set(targets.map(\.id))
    let tokensByID = Dictionary(
      uniqueKeysWithValues: targets.map { ($0.id, $0.fleetConnectionToken) }
    )
    errorInspectionTaskID = taskID
    errorInspectionTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let pollToken = UUID()
      var didApplyAny = false
      var completedSequences: [UUID: UInt64] = [:]
      let startSequences = Dictionary(
        uniqueKeysWithValues: targetIDs.map { ($0, self.lastAcceptedSequenceByProfile[$0] ?? 0) }
      )
      self.activeRefreshCount += 1
      self.isRefreshing = true
      for id in targetIDs {
        self.activePollTokensByServer[id, default: []].insert(pollToken)
        self.recordsByID[id]?.isPolling = true
      }
      _ = self.refreshServerStatesOnly(localeID: L10n.currentLocale)
      defer {
        self.activeRefreshCount = max(0, self.activeRefreshCount - 1)
        self.isRefreshing = self.activeRefreshCount > 0
        for id in targetIDs {
          if var tokenSet = self.activePollTokensByServer[id] {
            tokenSet.remove(pollToken)
            if tokenSet.isEmpty {
              self.activePollTokensByServer.removeValue(forKey: id)
            } else {
              self.activePollTokensByServer[id] = tokenSet
            }
          }
          self.recordsByID[id]?.isPolling =
            !(self.activePollTokensByServer[id]?.isEmpty ?? true)
        }
        let wasCurrentTask = self.errorInspectionTaskID == taskID
        if wasCurrentTask {
          self.errorInspectionTask = nil
          self.errorInspectionTaskID = nil
        }
        if self.isActive {
          let shouldReschedule =
            wasCurrentTask
            && !Task.isCancelled
            && self.sceneActivity == .active
            && self.activeFilter == .errors
            && self.uninspectedScopedQBittorrentProfiles().contains { profile in
              guard self.recordsByID[profile.id]?.lastSnapshot?.isConnected == true else {
                return false
              }
              if !targetIDs.contains(profile.id) {
                return true
              }
              let baselineSequence =
                completedSequences[profile.id] ?? startSequences[profile.id] ?? 0
              let currentSequence = self.lastAcceptedSequenceByProfile[profile.id] ?? 0
              return currentSequence > baselineSequence
            }
          if shouldReschedule {
            self.scheduleErrorInspectionIfNeeded()
          }
          if didApplyAny {
            self.rebuildDerivedState()
          } else {
            _ = self.refreshServerStatesOnly(localeID: L10n.currentLocale)
            if wasCurrentTask {
              self.scheduleOrRunProjection(localeID: L10n.currentLocale)
            }
          }
        }
      }

      let controlTask = self.monitorControlTask
      await controlTask?.value
      guard !Task.isCancelled,
        self.isActive,
        self.scopeGeneration == expectedGen,
        self.activeFilter == .errors,
        self.errorInspectionTaskID == taskID
      else {
        return
      }

      let updates = await self.fleetMonitor.pollAllUpdatesOnce(
        profiles: targets,
        forceSessionFetch: false,
        inspectErrorProfileIDs: targetIDs
      )
      guard !Task.isCancelled,
        self.isActive,
        self.scopeGeneration == expectedGen,
        self.activeFilter == .errors,
        self.errorInspectionTaskID == taskID
      else {
        return
      }
      for (id, update) in updates where tokensByID[id] == update.connectionToken {
        completedSequences[id] = max(completedSequences[id] ?? 0, update.sequence)
        if self.applyUpdateIfCurrent(
          update,
          expectedGeneration: expectedGen,
          scheduleProjection: false
        ) {
          didApplyAny = true
        }
      }
    }
  }

  private func cancelErrorInspection() {
    guard let task = errorInspectionTask else { return }
    errorInspectionTask = nil
    errorInspectionTaskID = nil
    task.cancel()
  }

  private func pollableProfilesList() -> [ServerProfile] {
    orderedServerIDs.compactMap { id in
      guard let record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
        return nil
      }
      return record.saved.profile
    }
  }

  private func activeServerTokensMap() -> [UUID: String] {
    var activeTokens: [UUID: String] = [:]
    activeTokens.reserveCapacity(orderedServerIDs.count)
    for id in orderedServerIDs {
      guard let record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
        continue
      }
      activeTokens[id] = record.saved.profile.fleetConnectionToken
    }
    return activeTokens
  }

  private func syncRecords(with servers: [SavedServerState]) -> Set<UUID> {
    let incomingIDs = servers.map(\.id)
    let incomingSet = Set(incomingIDs)
    orderedServerIDs = incomingIDs
    if let serverFilterID, !incomingSet.contains(serverFilterID) {
      self.serverFilterID = nil
    }
    var invalidatedIDs = Set<UUID>()

    for existingID in Array(recordsByID.keys) where !incomingSet.contains(existingID) {
      recordsByID.removeValue(forKey: existingID)
      activeRefreshTasks[existingID]?.cancel()
      activeRefreshTasks.removeValue(forKey: existingID)
      activeRefreshTaskTokens.removeValue(forKey: existingID)
      activePollTokensByServer.removeValue(forKey: existingID)
      invalidatedIDs.insert(existingID)
    }

    for saved in servers {
      if var existing = recordsByID[saved.id] {
        let tokenChanged =
          existing.saved.profile.fleetConnectionToken != saved.profile.fleetConnectionToken
        existing.saved = saved
        if tokenChanged || saved.credentialLoadWarning != nil {
          existing.lastSnapshot = nil
          existing.lastKnownSummaries = []
          nextSummariesRevision &+= 1
          existing.summariesRevision = nextSummariesRevision
          existing.cachedErrorCount = 0
          existing.lastSuccessfulUpdatedAt = nil
          existing.lastErrorMessage = nil
          existing.isStaleByAge = false
          existing.isPolling = false
          existing.didInspectTrackersForErrors = false
          existing.hasIncompleteTrackerInspection = false
          existing.hasTrackerInspectionBaseline = false
          activeRefreshTasks[saved.id]?.cancel()
          activeRefreshTasks.removeValue(forKey: saved.id)
          activeRefreshTaskTokens.removeValue(forKey: saved.id)
          activePollTokensByServer.removeValue(forKey: saved.id)
          invalidatedIDs.insert(saved.id)
        }
        recordsByID[saved.id] = existing
      } else {
        var record = ServerRecord(saved: saved)
        nextSummariesRevision &+= 1
        record.summariesRevision = nextSummariesRevision
        recordsByID[saved.id] = record
      }
    }
    return invalidatedIDs
  }

  @discardableResult
  private func applyUpdateIfCurrent(
    _ update: FleetSnapshotUpdate,
    expectedGeneration: UInt64,
    scheduleProjection: Bool = true
  ) -> Bool {
    guard isActive, scopeGeneration == expectedGeneration else { return false }
    let id = update.snapshot.id
    guard var record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
      return false
    }
    guard record.saved.profile.fleetConnectionToken == update.connectionToken else {
      return false
    }
    let lastSequence = lastAcceptedSequenceByProfile[id] ?? 0
    guard update.sequence > lastSequence else {
      return false
    }
    lastAcceptedSequenceByProfile[id] = update.sequence

    // Reconciliation emits a placeholder before the first poll. It cannot clear a failure.
    if update.snapshot.health == .connecting, record.lastSnapshot?.health == .error {
      return false
    }
    let isScopedQBitErrorView =
      activeFilter == .errors
      && record.saved.profile.engine == .qbittorrent
      && (serverFilterID == nil || serverFilterID == id)
    if isScopedQBitErrorView,
      record.lastSnapshot?.isConnected == true,
      update.snapshot.isConnected,
      record.didInspectTrackersForErrors || record.hasTrackerInspectionBaseline,
      !update.snapshot.didInspectTrackersForErrors,
      record.lastSnapshot?.connectionGeneration == update.snapshot.connectionGeneration
    {
      let incoming = update.snapshot
      let mergeResult = Self.mergeLightweightSummaries(
        incoming: incoming.torrentSummaries,
        previous: record.lastKnownSummaries
      )
      let mergedSummaries = mergeResult.summaries
      let mergedErrorCount = mergedSummaries.filter(\.hasError).count
      let hasIncompleteCoverage: Bool
      let didInspectAll: Bool
      if mergedSummaries.isEmpty {
        hasIncompleteCoverage = false
        didInspectAll = true
      } else {
        hasIncompleteCoverage =
          record.hasIncompleteTrackerInspection || mergeResult.hasMissingCoverage
        didInspectAll = record.didInspectTrackersForErrors && !mergeResult.hasMissingCoverage
      }
      let mergedHealth = FleetServerSnapshot.deriveHealth(
        isMonitoringEnabled: incoming.isMonitoringEnabled,
        isConnected: true,
        isPTSafe: incoming.isPTSafe,
        errorTorrentCount: mergedErrorCount,
        lastErrorMessage: nil
      )
      record.lastSnapshot = FleetServerSnapshot(
        id: incoming.id,
        profileName: incoming.profileName,
        displayAddress: incoming.displayAddress,
        engine: incoming.engine,
        isSelected: incoming.isSelected,
        isMonitoringEnabled: incoming.isMonitoringEnabled,
        health: mergedHealth,
        isConnected: true,
        downloadSpeed: incoming.downloadSpeed,
        uploadSpeed: incoming.uploadSpeed,
        activeTorrentCount: incoming.activeTorrentCount,
        totalTorrentCount: incoming.totalTorrentCount,
        errorTorrentCount: mergedErrorCount,
        isPTSafe: incoming.isPTSafe,
        unsafeProtocols: incoming.unsafeProtocols,
        lastErrorMessage: nil,
        lastUpdatedAt: incoming.lastUpdatedAt,
        connectionGeneration: incoming.connectionGeneration,
        torrentSummaries: mergedSummaries,
        didInspectTrackersForErrors: didInspectAll,
        hasIncompleteTrackerInspection: hasIncompleteCoverage
      )
      record.lastKnownSummaries = mergedSummaries
      nextSummariesRevision &+= 1
      record.summariesRevision = nextSummariesRevision
      record.cachedErrorCount = mergedErrorCount
      pruneSelectedScopedID(for: id, summaries: mergedSummaries)
      record.lastSuccessfulUpdatedAt = incoming.lastUpdatedAt ?? now()
      record.lastErrorMessage = nil
      record.isStaleByAge = false
      record.didInspectTrackersForErrors = didInspectAll
      record.hasIncompleteTrackerInspection = hasIncompleteCoverage
      record.hasTrackerInspectionBaseline = true
      recordsByID[id] = record
      if let checkedAt = update.safetyUpdatedAt, incoming.isPTSafe != true {
        onSafetyInvalidated?(id, checkedAt)
      }
      if mergeResult.hasMissingCoverage, !mergedSummaries.isEmpty, activeManualRefreshCount == 0 {
        scheduleErrorInspectionIfNeeded()
      }
      if scheduleProjection {
        rebuildDerivedState()
      }
      return true
    }
    record.lastSnapshot = update.snapshot
    if update.snapshot.isConnected {
      record.lastKnownSummaries = update.snapshot.torrentSummaries
      nextSummariesRevision &+= 1
      record.summariesRevision = nextSummariesRevision
      record.cachedErrorCount = update.snapshot.errorTorrentCount
      pruneSelectedScopedID(for: id, summaries: record.lastKnownSummaries)
      record.lastSuccessfulUpdatedAt = update.snapshot.lastUpdatedAt ?? now()
      record.lastErrorMessage = nil
      record.isStaleByAge = false
      record.didInspectTrackersForErrors = update.snapshot.didInspectTrackersForErrors
      record.hasIncompleteTrackerInspection = update.snapshot.hasIncompleteTrackerInspection
      record.hasTrackerInspectionBaseline = update.snapshot.didInspectTrackersForErrors
    } else if update.snapshot.health == .error {
      record.lastErrorMessage = update.snapshot.lastErrorMessage
      record.didInspectTrackersForErrors = false
      record.hasIncompleteTrackerInspection = false
      record.hasTrackerInspectionBaseline = false
    }
    recordsByID[id] = record
    let snapshot = update.snapshot
    if let checkedAt = update.safetyUpdatedAt,
      snapshot.health == .error || (snapshot.isConnected && snapshot.isPTSafe != true)
    {
      onSafetyInvalidated?(id, checkedAt)
    }
    if isScopedQBitErrorView,
      snapshot.isConnected,
      !snapshot.didInspectTrackersForErrors,
      !snapshot.hasIncompleteTrackerInspection,
      activeManualRefreshCount == 0
    {
      scheduleErrorInspectionIfNeeded()
    }
    if scheduleProjection {
      rebuildDerivedState()
    }
    return true
  }

  private func pruneSelectedScopedID(for serverID: UUID, summaries: [FleetTorrentSummary]) {
    guard let selectedScopedID, selectedScopedID.serverID == serverID else { return }
    var matchCount = 0
    for summary in summaries where summary.id == selectedScopedID.torrentID {
      matchCount += 1
      if matchCount >= 2 { break }
    }
    if matchCount != 1 {
      self.selectedScopedID = nil
    }
  }

  private struct LightweightMergeResult {
    let summaries: [FleetTorrentSummary]
    let hasMissingCoverage: Bool
  }

  private static func mergeLightweightSummaries(
    incoming: [FleetTorrentSummary],
    previous: [FleetTorrentSummary]
  ) -> LightweightMergeResult {
    var previousCounts: [TorrentID: Int] = [:]
    var previousByID: [TorrentID: FleetTorrentSummary] = [:]
    previousCounts.reserveCapacity(previous.count)
    previousByID.reserveCapacity(previous.count)
    for summary in previous {
      let count = (previousCounts[summary.id] ?? 0) + 1
      previousCounts[summary.id] = count
      if count == 1 {
        previousByID[summary.id] = summary
      } else {
        previousByID.removeValue(forKey: summary.id)
      }
    }

    var incomingCounts: [TorrentID: Int] = [:]
    incomingCounts.reserveCapacity(incoming.count)
    for summary in incoming {
      incomingCounts[summary.id, default: 0] += 1
    }

    var hasMissingCoverage = false
    var merged: [FleetTorrentSummary] = []
    merged.reserveCapacity(incoming.count)

    for current in incoming {
      guard incomingCounts[current.id] == 1,
        let prior = previousByID[current.id]
      else {
        hasMissingCoverage = true
        merged.append(current)
        continue
      }

      let trackerMetadataOmitted =
        current.primaryTrackerHost == nil && !current.hasTrackerEvidence
      if !trackerMetadataOmitted, current.primaryTrackerHost != prior.primaryTrackerHost {
        hasMissingCoverage = true
        merged.append(current)
        continue
      }

      let isUnprobedSingleTracker =
        current.primaryTrackerHost != nil && prior.allTrackerHosts.count <= 1
      let shouldPreserveError =
        !current.hasError
        && prior.hasError
        && prior.hasTrackerAnnounceError
        && !isUnprobedSingleTracker

      if shouldPreserveError {
        merged.append(
          Self.preservingTrackerMetadata(on: current, from: prior, preserveError: true)
        )
      } else if prior.allTrackerHosts.count > current.allTrackerHosts.count
        || (trackerMetadataOmitted && prior.primaryTrackerHost != nil)
      {
        merged.append(
          Self.preservingTrackerMetadata(on: current, from: prior, preserveError: false)
        )
      } else {
        merged.append(current)
      }
    }

    return LightweightMergeResult(summaries: merged, hasMissingCoverage: hasMissingCoverage)
  }

  private static func preservingTrackerMetadata(
    on current: FleetTorrentSummary,
    from prior: FleetTorrentSummary,
    preserveError: Bool
  ) -> FleetTorrentSummary {
    let allHosts =
      prior.allTrackerHosts.count > current.allTrackerHosts.count
      ? prior.allTrackerHosts
      : current.allTrackerHosts
    return FleetTorrentSummary(
      id: current.id,
      name: current.name,
      hasNameEvidence: current.hasNameEvidence,
      status: current.status,
      hasStatusEvidence: current.hasStatusEvidence,
      percentDone: current.percentDone,
      totalSize: current.totalSize,
      rateDownload: current.rateDownload,
      rateUpload: current.rateUpload,
      hasError: preserveError ? true : current.hasError,
      hasTrackerAnnounceError: preserveError
        ? prior.hasTrackerAnnounceError
        : current.hasTrackerAnnounceError,
      redactedErrorMessage: preserveError
        ? prior.redactedErrorMessage
        : current.redactedErrorMessage,
      primaryTrackerHost: current.primaryTrackerHost ?? prior.primaryTrackerHost,
      allTrackerHosts: allHosts,
      labels: current.labels,
      transmissionID: current.transmissionID,
      category: current.category,
      hasCategoryEvidence: current.hasCategoryEvidence,
      downloadDir: current.downloadDir,
      uploadRatio: current.uploadRatio,
      secondsSeeding: current.secondsSeeding,
      addedDate: current.addedDate,
      uploadedEver: current.uploadedEver,
      peersConnected: current.peersConnected,
      isPrivate: current.isPrivate,
      isCompleted: current.isCompleted,
      hasTrackerEvidence: current.hasTrackerEvidence || prior.hasTrackerEvidence
    )
  }

  private func rebuildDerivedState() {
    guard isActive else {
      viewState = .inactive
      return
    }
    let localeID = L10n.currentLocale
    guard refreshServerStatesOnly(localeID: localeID) else { return }
    scheduleOrRunProjection(localeID: localeID)
  }

  @discardableResult
  private func refreshServerStatesOnly(localeID: String) -> Bool {
    guard isActive else {
      viewState = .inactive
      return false
    }
    guard !orderedServerIDs.isEmpty else {
      cancelActiveProjection()
      serverStates = []
      aggregateSummary = .empty
      if !visibleRows.isEmpty {
        visibleRows = []
        visibleRowsVersion &+= 1
      }
      filterCounts = Self.emptyFilterCounts()
      viewState = .noServers
      return false
    }

    var builtStates: [CombinedServerState] = []
    var telemetryList: [FleetServerTelemetry] = []
    builtStates.reserveCapacity(orderedServerIDs.count)
    telemetryList.reserveCapacity(orderedServerIDs.count)

    for id in orderedServerIDs {
      guard let record = recordsByID[id] else { continue }
      let state = buildServerState(from: record, localeID: localeID)
      builtStates.append(state)
      telemetryList.append(
        FleetServerTelemetry(
          id: state.id,
          profileName: state.profileName,
          displayAddress: state.redactedEndpoint,
          engine: state.engine,
          isSelected: false,
          isMonitoringEnabled: state.canPoll,
          health: state.health,
          isConnected: state.isConnected,
          downloadSpeed: state.downloadSpeed,
          uploadSpeed: state.uploadSpeed,
          activeTorrentCount: state.activeTorrentCount,
          totalTorrentCount: state.totalTorrentCount,
          errorTorrentCount: state.errorTorrentCount,
          isPTSafe: state.isPTSafe,
          unsafeProtocols: state.unsafeProtocols,
          lastErrorMessage: state.lastErrorMessage,
          lastUpdatedAt: state.lastUpdatedAt
        )
      )
    }

    serverStates = builtStates
    aggregateSummary = FleetAggregateSummary.aggregate(from: telemetryList)
    return true
  }

  private func scopedStatesList(from states: [CombinedServerState]) -> [CombinedServerState] {
    guard let serverFilterID else { return states }
    return states.filter { $0.id == serverFilterID }
  }

  private func totalScopedSummaryCount(for scopedStates: [CombinedServerState]) -> Int {
    var total = 0
    for state in scopedStates {
      total += recordsByID[state.id]?.lastKnownSummaries.count ?? 0
    }
    return total
  }

  private func scheduleOrRunProjection(localeID: String) {
    guard isActive else {
      viewState = .inactive
      return
    }
    guard !orderedServerIDs.isEmpty else {
      cancelActiveProjection()
      if !visibleRows.isEmpty {
        visibleRows = []
        visibleRowsVersion &+= 1
      }
      filterCounts = Self.emptyFilterCounts()
      viewState = .noServers
      return
    }

    let scopedStates = scopedStatesList(from: serverStates)
    let totalCount = totalScopedSummaryCount(for: scopedStates)
    let expectedGen = scopeGeneration

    cancelActiveProjection()
    let version = projectionVersion

    if totalCount == 0 {
      if !visibleRows.isEmpty {
        visibleRows = []
        visibleRowsVersion &+= 1
      }
      filterCounts = Self.emptyFilterCounts()
      viewState = resolveViewState(
        hasRows: false,
        totalScopedCount: 0,
        scopedStates: scopedStates,
        localeID: localeID
      )
      committedProjectionVersion = version
      return
    }

    if totalCount <= syncProjectionThreshold {
      let request = makeProjectionRequest(
        version: version,
        scopeGeneration: expectedGen,
        localeID: localeID,
        scopedStates: scopedStates
      )
      let result = CombinedTransferProjector.computeSynchronously(request: request)
      commitProjectionResult(
        result,
        expectedGeneration: expectedGen,
        wasOffMainThread: false
      )
      return
    }

    let taskID = UUID()
    let query = searchQuery
    let filter = activeFilter
    let filterServerID = serverFilterID
    let didStartHook = projectionDidStartForTesting
    activeProjectionTaskID = taskID
    activeProjectionTask = Task { @MainActor [weak self] in
      // Yield one turn so synchronous bursts of typing or poll snapshots coalesce.
      await Task.yield()
      guard let self else { return }
      guard !Task.isCancelled,
        self.isActive,
        self.scopeGeneration == expectedGen,
        self.projectionVersion == version,
        self.activeProjectionTaskID == taskID
      else {
        if self.activeProjectionTaskID == taskID {
          self.activeProjectionTask = nil
          self.activeProjectionTaskID = nil
        }
        return
      }

      let currentScopedStates = self.scopedStatesList(from: self.serverStates)
      let request = self.makeProjectionRequest(
        version: version,
        scopeGeneration: expectedGen,
        localeID: localeID,
        scopedStates: currentScopedStates,
        query: query,
        filter: filter,
        serverFilterID: filterServerID,
        didStartHook: didStartHook
      )
      let projector = self.projector
      let result = await projector.project(request: request)
      if self.activeProjectionTaskID == taskID {
        self.activeProjectionTask = nil
        self.activeProjectionTaskID = nil
      }
      guard !Task.isCancelled,
        let result,
        self.isActive,
        self.scopeGeneration == expectedGen,
        self.projectionVersion == version
      else {
        return
      }
      self.commitProjectionResult(
        result,
        expectedGeneration: expectedGen,
        wasOffMainThread: true
      )
    }
  }

  private func makeProjectionRequest(
    version: UInt64,
    scopeGeneration: UInt64,
    localeID: String,
    scopedStates: [CombinedServerState],
    query: String? = nil,
    filter: TorrentFilter? = nil,
    serverFilterID: UUID?? = nil,
    didStartHook: (@Sendable (UInt64) async -> Void)? = nil
  ) -> CombinedTransferProjector.ProjectionRequest {
    let activeTokens = activeServerTokensMap()
    var inputs: [CombinedTransferProjector.ServerInput] = []
    inputs.reserveCapacity(scopedStates.count)
    for state in scopedStates {
      guard let record = recordsByID[state.id], record.saved.credentialLoadWarning == nil else {
        continue
      }
      inputs.append(
        CombinedTransferProjector.ServerInput(
          header: CombinedTransferProjector.ServerHeader(
            id: state.id,
            profileName: state.profileName,
            engine: state.engine,
            health: state.health,
            isStale: state.isStale
          ),
          connectionToken: state.fleetConnectionToken,
          summariesRevision: record.summariesRevision,
          summaries: record.lastKnownSummaries
        )
      )
    }
    return CombinedTransferProjector.ProjectionRequest(
      version: version,
      scopeGeneration: scopeGeneration,
      localeID: localeID,
      activeFilter: filter ?? activeFilter,
      serverFilterID: serverFilterID ?? self.serverFilterID,
      searchQuery: query ?? searchQuery,
      activeServerTokens: activeTokens,
      scopedServers: inputs,
      didStartHook: didStartHook
    )
  }

  private func commitProjectionResult(
    _ result: CombinedTransferProjector.ProjectionResult,
    expectedGeneration: UInt64,
    wasOffMainThread: Bool
  ) {
    guard isActive,
      scopeGeneration == expectedGeneration,
      result.version == projectionVersion
    else {
      return
    }
    var errorCountsChanged = false
    for update in result.perServerErrorCounts {
      if var record = recordsByID[update.serverID],
        record.summariesRevision == update.summariesRevision,
        record.cachedErrorCount != update.errorCount
      {
        record.cachedErrorCount = update.errorCount
        recordsByID[update.serverID] = record
        errorCountsChanged = true
      }
    }
    if errorCountsChanged {
      _ = refreshServerStatesOnly(localeID: result.localeID)
    }

    visibleRows = result.visibleRows
    visibleRowsVersion &+= 1
    filterCounts = result.filterCounts
    let currentScopedStates = scopedStatesList(from: serverStates)
    viewState = resolveViewState(
      hasRows: !result.visibleRows.isEmpty,
      totalScopedCount: result.totalScopedCount,
      scopedStates: currentScopedStates,
      localeID: result.localeID
    )
    committedProjectionVersion = result.version
    completedProjectionCountForTesting += 1
    lastProjectionWasOffMainThreadForTesting = wasOffMainThread && result.ranOffMainThread
    lastProjectionReusedEntriesForTesting = result.reusedEntryCount
    lastProjectionBuiltEntriesForTesting = result.builtEntryCount
    lastProjectionSortedServersForTesting = result.sortedServerCount
  }

  private func resolveViewState(
    hasRows: Bool,
    totalScopedCount: Int,
    scopedStates: [CombinedServerState],
    localeID: String
  ) -> CombinedTransferViewState {
    if hasRows {
      return .populated
    }
    if activeFilter == .errors,
      isInspectingErrors,
      scopedStates.contains(where: {
        $0.isConnected && $0.engine == .qbittorrent && !$0.didInspectTrackersForErrors
      })
    {
      return .loading
    }
    if totalScopedCount > 0 {
      return .noResults(totalCount: totalScopedCount)
    }
    let anyConnected = scopedStates.contains(where: \.isConnected)
    let anyConnecting = scopedStates.contains(where: { $0.health == .connecting })
    if anyConnecting && !anyConnected {
      return .loading
    }
    if !anyConnected {
      let scopedServer = serverFilterID.flatMap { targetID in
        scopedStates.first { $0.id == targetID }
      }
      let fallbackMessage: String
      if let scopedServer, scopedStates.count == 1 {
        fallbackMessage = L10n.format(
          "%@ is currently offline.",
          locale: localeID,
          scopedServer.profileName
        )
      } else {
        fallbackMessage = L10n.string(
          "All configured servers are currently offline.",
          locale: localeID
        )
      }
      let offlineMessage =
        scopedStates.compactMap { state -> String? in
          let candidate = state.credentialLoadWarning ?? state.lastErrorMessage
          guard let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          else {
            return nil
          }
          return candidate
        }.first ?? fallbackMessage
      return .allOffline(message: offlineMessage)
    }
    return .empty
  }

  private func buildServerState(
    from record: ServerRecord,
    localeID: String
  ) -> CombinedServerState {
    let profile = record.saved.profile
    if let warning = record.saved.credentialLoadWarning {
      return CombinedServerState(
        id: profile.id,
        profileName: profile.name,
        redactedEndpoint: record.saved.redactedEndpoint,
        engine: profile.engine,
        health: .error,
        isConnected: false,
        isStale: !record.lastKnownSummaries.isEmpty,
        freshnessState: .stale(
          lastUpdated: record.lastSuccessfulUpdatedAt,
          reason: .refreshFailed(message: warning, consecutiveFailures: 1, nextRetryDelay: 0)
        ),
        downloadSpeed: 0,
        uploadSpeed: 0,
        activeTorrentCount: 0,
        totalTorrentCount: record.lastKnownSummaries.count,
        errorTorrentCount: record.cachedErrorCount,
        isPTSafe: nil,
        unsafeProtocols: [],
        lastErrorMessage: warning,
        credentialLoadWarning: warning,
        lastUpdatedAt: record.lastSuccessfulUpdatedAt,
        isPolling: false,
        fleetConnectionToken: profile.fleetConnectionToken
      )
    }

    let snapshot = record.lastSnapshot
    let isConnected = snapshot?.isConnected ?? false
    let health = snapshot?.health ?? .connecting
    let errorMessage = snapshot?.lastErrorMessage ?? record.lastErrorMessage
    let isStale: Bool
    let freshness: TransferFreshnessState

    if isConnected, let updatedAt = record.lastSuccessfulUpdatedAt {
      if record.isStaleByAge {
        isStale = true
        freshness = .stale(lastUpdated: updatedAt, reason: .agedOut)
      } else {
        isStale = false
        freshness = .fresh(lastUpdated: updatedAt)
      }
    } else if health == .error {
      isStale = true
      freshness = .stale(
        lastUpdated: record.lastSuccessfulUpdatedAt,
        reason: .refreshFailed(
          message: errorMessage
            ?? L10n.string("Unable to connect to server.", locale: localeID),
          consecutiveFailures: 1,
          nextRetryDelay: 0
        )
      )
    } else if let updatedAt = record.lastSuccessfulUpdatedAt {
      isStale = record.isStaleByAge
      freshness =
        record.isStaleByAge
        ? .stale(lastUpdated: updatedAt, reason: .agedOut)
        : .fresh(lastUpdated: updatedAt)
    } else {
      isStale = false
      freshness = .initial
    }

    let summaries = record.lastKnownSummaries
    return CombinedServerState(
      id: profile.id,
      profileName: profile.name,
      redactedEndpoint: record.saved.redactedEndpoint,
      engine: profile.engine,
      health: health,
      isConnected: isConnected,
      isStale: isStale,
      freshnessState: freshness,
      downloadSpeed: isConnected ? (snapshot?.downloadSpeed ?? 0) : 0,
      uploadSpeed: isConnected ? (snapshot?.uploadSpeed ?? 0) : 0,
      activeTorrentCount: isConnected ? (snapshot?.activeTorrentCount ?? 0) : 0,
      totalTorrentCount: isConnected
        ? (snapshot?.totalTorrentCount ?? summaries.count)
        : summaries.count,
      errorTorrentCount: isConnected
        ? (snapshot?.errorTorrentCount ?? record.cachedErrorCount)
        : record.cachedErrorCount,
      isPTSafe: isConnected ? snapshot?.isPTSafe : nil,
      unsafeProtocols: isConnected ? (snapshot?.unsafeProtocols ?? []) : [],
      lastErrorMessage: errorMessage,
      credentialLoadWarning: nil,
      lastUpdatedAt: record.lastSuccessfulUpdatedAt,
      isPolling: record.isPolling,
      didInspectTrackersForErrors: isConnected ? record.didInspectTrackersForErrors : false,
      hasIncompleteTrackerInspection: isConnected ? record.hasIncompleteTrackerInspection : false,
      fleetConnectionToken: profile.fleetConnectionToken
    )
  }

  private static func emptyFilterCounts() -> [TorrentFilter: Int] {
    var counts: [TorrentFilter: Int] = [:]
    for filter in TorrentFilter.mobileCombinedCases {
      counts[filter] = 0
    }
    return counts
  }
}

private actor CombinedTransferProjector {
  struct ServerHeader: Equatable, Sendable {
    let id: UUID
    let profileName: String
    let engine: EngineKind
    let health: FleetHealthStatus
    let isStale: Bool
  }

  struct ServerInput: Sendable {
    let header: ServerHeader
    let connectionToken: String
    let summariesRevision: UInt64
    let summaries: [FleetTorrentSummary]
  }

  struct ServerErrorCountUpdate: Sendable {
    let serverID: UUID
    let summariesRevision: UInt64
    let errorCount: Int
  }

  struct ProjectionRequest: Sendable {
    let version: UInt64
    let scopeGeneration: UInt64
    let localeID: String
    let activeFilter: TorrentFilter
    let serverFilterID: UUID?
    let searchQuery: String
    let activeServerTokens: [UUID: String]
    let scopedServers: [ServerInput]
    let didStartHook: (@Sendable (UInt64) async -> Void)?
  }

  struct ProjectionResult: Sendable {
    let version: UInt64
    let localeID: String
    let visibleRows: [CombinedTransferRowPresentation]
    let filterCounts: [TorrentFilter: Int]
    let totalScopedCount: Int
    let perServerErrorCounts: [ServerErrorCountUpdate]
    let ranOffMainThread: Bool
    let reusedEntryCount: Int
    let builtEntryCount: Int
    let sortedServerCount: Int
  }

  private struct EntryCacheKey: Hashable, Sendable {
    let torrentID: TorrentID
    let transmissionID: Int?
  }

  private struct PreparedSearchRecord: Sendable {
    let name: String
    let hasNameEvidence: Bool
    let allTrackerHosts: [String]
    let labels: [String]
    let redactedErrorMessage: String?
    let foldedName: String
    let foldedHosts: [String]
    let foldedLabels: [String]
    let foldedError: String

    func hasSameSourceFields(as summary: FleetTorrentSummary) -> Bool {
      name == summary.name
        && hasNameEvidence == summary.hasNameEvidence
        && allTrackerHosts == summary.allTrackerHosts
        && labels == summary.labels
        && redactedErrorMessage == summary.redactedErrorMessage
    }

    func matchesAll(_ tokens: [String]) -> Bool {
      for token in tokens {
        if foldedName.contains(token) { continue }
        if foldedHosts.contains(where: { $0.contains(token) }) { continue }
        if foldedLabels.contains(where: { $0.contains(token) }) { continue }
        if !foldedError.isEmpty && foldedError.contains(token) { continue }
        return false
      }
      return true
    }
  }

  private struct PreparedTransferEntry: Sendable {
    let summary: FleetTorrentSummary
    let presentation: CombinedTransferRowPresentation
    let searchRecord: PreparedSearchRecord
    let filterMask: UInt8

    func sortKeyMatches(_ other: PreparedTransferEntry) -> Bool {
      presentation.hasError == other.presentation.hasError
        && summary.isActive == other.summary.isActive
        && presentation.name == other.presentation.name
        && presentation.scopedID.id == other.presentation.scopedID.id
        && presentation.id == other.presentation.id
    }

    func withServerHeader(_ header: ServerHeader) -> PreparedTransferEntry {
      PreparedTransferEntry(
        summary: summary,
        presentation: presentation.withServerHeader(
          serverID: header.id,
          serverName: header.profileName,
          engine: header.engine,
          serverHealth: header.health,
          isServerStale: header.isStale
        ),
        searchRecord: searchRecord,
        filterMask: filterMask
      )
    }
  }

  private struct PreparedServerCache: Sendable {
    let header: ServerHeader
    let connectionToken: String
    let summariesRevision: UInt64
    let localeID: String
    let foldedServerName: String
    let foldedEngine: String
    let sortedEntries: [PreparedTransferEntry]
    let filterCounts: [TorrentFilter: Int]
  }

  private var cacheByServerID: [UUID: PreparedServerCache] = [:]
  private var latestSeenVersion: UInt64 = 0
  private var lastSeenGeneration: UInt64 = 0

  func clearCaches(throughGeneration expectedGeneration: UInt64) {
    guard lastSeenGeneration <= expectedGeneration else { return }
    cacheByServerID.removeAll()
    lastSeenGeneration = expectedGeneration
  }

  func pruneCaches(
    keepingTokens activeServerTokens: [UUID: String],
    throughGeneration expectedGeneration: UInt64
  ) {
    guard lastSeenGeneration <= expectedGeneration else { return }
    Self.pruneCacheEntries(in: &cacheByServerID, keepingTokens: activeServerTokens)
    lastSeenGeneration = expectedGeneration
  }

  func cachedServerIDs() -> Set<UUID> {
    Set(cacheByServerID.keys)
  }

  private static func pruneCacheEntries(
    in cacheByServerID: inout [UUID: PreparedServerCache],
    keepingTokens activeServerTokens: [UUID: String]
  ) {
    for id in Array(cacheByServerID.keys) {
      guard let activeToken = activeServerTokens[id],
        cacheByServerID[id]?.connectionToken == activeToken
      else {
        cacheByServerID.removeValue(forKey: id)
        continue
      }
    }
  }

  func project(request: ProjectionRequest) async -> ProjectionResult? {
    guard !Task.isCancelled else { return nil }
    if request.version < latestSeenVersion {
      return nil
    }
    latestSeenVersion = request.version
    lastSeenGeneration = max(lastSeenGeneration, request.scopeGeneration)

    if let hook = request.didStartHook {
      await hook(request.version)
      guard !Task.isCancelled, request.version == latestSeenVersion else {
        return nil
      }
    }

    // Prune removed servers, rotated credentials, or servers with credential warnings immediately.
    Self.pruneCacheEntries(in: &cacheByServerID, keepingTokens: request.activeServerTokens)

    let result = Self.executeProjection(
      request: request,
      cacheByServerID: &cacheByServerID,
      ranOffMainThread: Self.isCurrentlyOffMainThread(),
      allowCancellation: true
    )
    guard !Task.isCancelled, request.version == latestSeenVersion else {
      return nil
    }
    return result
  }

  static func computeSynchronously(request: ProjectionRequest) -> ProjectionResult {
    var ephemeralCache: [UUID: PreparedServerCache] = [:]
    let result = executeProjection(
      request: request,
      cacheByServerID: &ephemeralCache,
      ranOffMainThread: false,
      allowCancellation: false
    )
    if let result {
      return result
    }
    return ProjectionResult(
      version: request.version,
      localeID: request.localeID,
      visibleRows: [],
      filterCounts: emptyFilterCounts(),
      totalScopedCount: 0,
      perServerErrorCounts: [],
      ranOffMainThread: false,
      reusedEntryCount: 0,
      builtEntryCount: 0,
      sortedServerCount: 0
    )
  }

  private static func isCurrentlyOffMainThread() -> Bool {
    !Thread.isMainThread
  }

  private static func executeProjection(
    request: ProjectionRequest,
    cacheByServerID: inout [UUID: PreparedServerCache],
    ranOffMainThread: Bool,
    allowCancellation: Bool
  ) -> ProjectionResult? {
    let locale = Locale(identifier: request.localeID)
    let queryTokens =
      request.searchQuery
      .components(separatedBy: .whitespacesAndNewlines)
      .map {
        FleetSearchEngine.fold(
          $0.trimmingCharacters(in: .whitespacesAndNewlines),
          locale: locale
        )
      }
      .filter { !$0.isEmpty }

    let filterBit = filterMaskBit(for: request.activeFilter)
    var totalCounts = emptyFilterCounts()
    var totalScopedCount = 0
    var perServerRows: [[CombinedTransferRowPresentation]] = []
    perServerRows.reserveCapacity(request.scopedServers.count)
    var errorCounts: [ServerErrorCountUpdate] = []
    errorCounts.reserveCapacity(request.scopedServers.count)

    var reusedEntryCount = 0
    var builtEntryCount = 0
    var sortedServerCount = 0

    for input in request.scopedServers {
      if allowCancellation && Task.isCancelled { return nil }
      guard request.activeServerTokens[input.header.id] == input.connectionToken else {
        continue
      }

      let existing =
        cacheByServerID[input.header.id].flatMap { cached in
          cached.connectionToken == input.connectionToken ? cached : nil
        }

      // Never replace a newer cached revision with an older one.
      let cache: PreparedServerCache
      if let existing, existing.summariesRevision > input.summariesRevision {
        cache = existing
        reusedEntryCount += cache.sortedEntries.count
      } else if let existing,
        existing.summariesRevision == input.summariesRevision,
        existing.localeID == request.localeID
      {
        if existing.header == input.header {
          cache = existing
          reusedEntryCount += cache.sortedEntries.count
        } else {
          let foldedServerName =
            existing.header.profileName == input.header.profileName
            ? existing.foldedServerName
            : FleetSearchEngine.fold(input.header.profileName, locale: locale)
          let foldedEngine =
            existing.header.engine == input.header.engine
            ? existing.foldedEngine
            : FleetSearchEngine.fold(input.header.engine.displayName, locale: locale)
          let updatedEntries = existing.sortedEntries.map { $0.withServerHeader(input.header) }
          let rebuilt = PreparedServerCache(
            header: input.header,
            connectionToken: input.connectionToken,
            summariesRevision: input.summariesRevision,
            localeID: request.localeID,
            foldedServerName: foldedServerName,
            foldedEngine: foldedEngine,
            sortedEntries: updatedEntries,
            filterCounts: existing.filterCounts
          )
          cacheByServerID[input.header.id] = rebuilt
          cache = rebuilt
          reusedEntryCount += updatedEntries.count
        }
      } else {
        guard
          let built = buildServerCache(
            input: input,
            previous: existing,
            localeID: request.localeID,
            locale: locale,
            allowCancellation: allowCancellation
          )
        else {
          return nil
        }
        cacheByServerID[input.header.id] = built.cache
        cache = built.cache
        reusedEntryCount += built.reusedCount
        builtEntryCount += built.builtCount
        if built.didSort {
          sortedServerCount += 1
        }
      }

      totalScopedCount += cache.sortedEntries.count
      for filter in TorrentFilter.mobileCombinedCases {
        totalCounts[filter, default: 0] += cache.filterCounts[filter] ?? 0
      }
      errorCounts.append(
        ServerErrorCountUpdate(
          serverID: cache.header.id,
          summariesRevision: cache.summariesRevision,
          errorCount: cache.filterCounts[.errors] ?? 0
        )
      )

      let remainingTokens: [String]
      if queryTokens.isEmpty {
        remainingTokens = []
      } else {
        remainingTokens = queryTokens.filter { token in
          !cache.foldedServerName.contains(token) && !cache.foldedEngine.contains(token)
        }
      }

      var serverMatches: [CombinedTransferRowPresentation] = []
      serverMatches.reserveCapacity(
        remainingTokens.isEmpty ? (cache.filterCounts[request.activeFilter] ?? 0) : 0
      )
      var scanned = 0
      for entry in cache.sortedEntries {
        if allowCancellation && (scanned & 511) == 0 && Task.isCancelled {
          return nil
        }
        scanned &+= 1
        guard (entry.filterMask & filterBit) != 0 else { continue }
        if remainingTokens.isEmpty || entry.searchRecord.matchesAll(remainingTokens) {
          serverMatches.append(entry.presentation)
        }
      }
      if !serverMatches.isEmpty {
        perServerRows.append(serverMatches)
      }
    }

    let mergedRows = mergeSortedRowLists(perServerRows)
    return ProjectionResult(
      version: request.version,
      localeID: request.localeID,
      visibleRows: mergedRows,
      filterCounts: totalCounts,
      totalScopedCount: totalScopedCount,
      perServerErrorCounts: errorCounts,
      ranOffMainThread: ranOffMainThread,
      reusedEntryCount: reusedEntryCount,
      builtEntryCount: builtEntryCount,
      sortedServerCount: sortedServerCount
    )
  }

  private struct BuiltCacheResult {
    let cache: PreparedServerCache
    let reusedCount: Int
    let builtCount: Int
    let didSort: Bool
  }

  private static func buildServerCache(
    input: ServerInput,
    previous: PreparedServerCache?,
    localeID: String,
    locale: Locale,
    allowCancellation: Bool
  ) -> BuiltCacheResult? {
    let sameLocale = previous?.localeID == localeID
    let foldedServerName: String
    if sameLocale, let previous, previous.header.profileName == input.header.profileName {
      foldedServerName = previous.foldedServerName
    } else {
      foldedServerName = FleetSearchEngine.fold(input.header.profileName, locale: locale)
    }
    let foldedEngine: String
    if sameLocale, let previous, previous.header.engine == input.header.engine {
      foldedEngine = previous.foldedEngine
    } else {
      foldedEngine = FleetSearchEngine.fold(input.header.engine.displayName, locale: locale)
    }

    var reusableIndicesByKey: [EntryCacheKey: [Int]] = [:]
    var cursorByKey: [EntryCacheKey: Int] = [:]
    let previousEntries = previous?.sortedEntries ?? []
    if !previousEntries.isEmpty {
      reusableIndicesByKey.reserveCapacity(previousEntries.count)
      for (index, entry) in previousEntries.enumerated() {
        let key = EntryCacheKey(
          torrentID: entry.summary.id,
          transmissionID: entry.summary.transmissionID
        )
        reusableIndicesByKey[key, default: []].append(index)
      }
    }

    let summaries = input.summaries
    var countByTorrentID: [TorrentID: Int] = [:]
    var countByEntryKey: [EntryCacheKey: Int] = [:]
    countByTorrentID.reserveCapacity(summaries.count)
    for summary in summaries {
      countByTorrentID[summary.id, default: 0] += 1
    }
    for summary in summaries where (countByTorrentID[summary.id] ?? 0) > 1 {
      let key = EntryCacheKey(torrentID: summary.id, transmissionID: summary.transmissionID)
      countByEntryKey[key, default: 0] += 1
    }
    var seenDuplicateKeyCount: [EntryCacheKey: Int] = [:]

    var canPreserveOrder =
      sameLocale
      && previous != nil
      && previous?.header.id == input.header.id
      && summaries.count == previousEntries.count
    var placedEntries: [PreparedTransferEntry?] =
      canPreserveOrder
      ? Array(repeating: nil, count: summaries.count)
      : []
    var builtEntries: [PreparedTransferEntry] = []
    if !canPreserveOrder {
      builtEntries.reserveCapacity(summaries.count)
    }

    var counts = emptyFilterCounts()
    var reusedCount = 0
    var builtCount = 0

    for (index, summary) in summaries.enumerated() {
      if allowCancellation && (index & 511) == 0 && Task.isCancelled {
        return nil
      }

      let key = EntryCacheKey(
        torrentID: summary.id,
        transmissionID: summary.transmissionID
      )
      let isAmbiguous = (countByTorrentID[summary.id] ?? 0) > 1
      let expectedRowID: String
      let baseScopedID = ScopedTorrentID(serverID: input.header.id, torrentID: summary.id).id
      if isAmbiguous {
        let keyOccurrence = seenDuplicateKeyCount[key, default: 0]
        seenDuplicateKeyCount[key] = keyOccurrence + 1
        let keyRepeats = (countByEntryKey[key] ?? 0) > 1
        if let txID = summary.transmissionID {
          if keyRepeats {
            expectedRowID = "\(baseScopedID)::tx:\(txID)::dup:\(keyOccurrence)"
          } else {
            expectedRowID = "\(baseScopedID)::tx:\(txID)"
          }
        } else {
          expectedRowID = "\(baseScopedID)::dup:\(keyOccurrence)"
        }
      } else {
        expectedRowID = baseScopedID
      }

      var previousEntry: PreparedTransferEntry?
      var previousIndex: Int?
      if let indices = reusableIndicesByKey[key] {
        let cursor = cursorByKey[key] ?? 0
        if cursor < indices.count {
          let idx = indices[cursor]
          cursorByKey[key] = cursor + 1
          previousIndex = idx
          previousEntry = previousEntries[idx]
        }
      }

      let entry: PreparedTransferEntry
      if let previousEntry, sameLocale {
        let identityUnchanged =
          previousEntry.presentation.id == expectedRowID
          && previousEntry.presentation.isIdentityAmbiguous == isAmbiguous
        if previousEntry.summary == summary && identityUnchanged {
          if previous?.header == input.header {
            entry = previousEntry
          } else {
            entry = previousEntry.withServerHeader(input.header)
          }
          reusedCount += 1
        } else {
          let searchRecord: PreparedSearchRecord
          if previousEntry.searchRecord.hasSameSourceFields(as: summary) {
            searchRecord = previousEntry.searchRecord
          } else {
            searchRecord = makeSearchRecord(for: summary, locale: locale)
          }
          let filterMask: UInt8
          if previousEntry.summary.status == summary.status
            && previousEntry.summary.hasStatusEvidence == summary.hasStatusEvidence
            && previousEntry.summary.isActive == summary.isActive
            && previousEntry.summary.hasError == summary.hasError
          {
            filterMask = previousEntry.filterMask
          } else {
            filterMask = computeFilterMask(for: summary)
          }
          let presentation = CombinedTransferRowPresentation(
            summary: summary,
            serverID: input.header.id,
            serverName: input.header.profileName,
            engine: input.header.engine,
            serverHealth: input.header.health,
            isServerStale: input.header.isStale,
            rowID: expectedRowID,
            isIdentityAmbiguous: isAmbiguous,
            previous: previousEntry.presentation,
            locale: localeID
          )
          entry = PreparedTransferEntry(
            summary: summary,
            presentation: presentation,
            searchRecord: searchRecord,
            filterMask: filterMask
          )
          builtCount += 1
        }
      } else {
        let searchRecord = makeSearchRecord(for: summary, locale: locale)
        let filterMask = computeFilterMask(for: summary)
        let presentation = CombinedTransferRowPresentation(
          summary: summary,
          serverID: input.header.id,
          serverName: input.header.profileName,
          engine: input.header.engine,
          serverHealth: input.header.health,
          isServerStale: input.header.isStale,
          rowID: expectedRowID,
          isIdentityAmbiguous: isAmbiguous,
          previous: nil,
          locale: localeID
        )
        entry = PreparedTransferEntry(
          summary: summary,
          presentation: presentation,
          searchRecord: searchRecord,
          filterMask: filterMask
        )
        builtCount += 1
      }

      accumulateFilterCounts(&counts, mask: entry.filterMask)

      if canPreserveOrder, let previousIndex, let previousEntry,
        previousEntry.sortKeyMatches(entry)
      {
        placedEntries[previousIndex] = entry
      } else {
        if canPreserveOrder {
          canPreserveOrder = false
          builtEntries.reserveCapacity(summaries.count)
          for placed in placedEntries {
            if let placed {
              builtEntries.append(placed)
            }
          }
          placedEntries.removeAll(keepingCapacity: false)
        }
        builtEntries.append(entry)
      }
    }

    let sortedEntries: [PreparedTransferEntry]
    let didSort: Bool
    if canPreserveOrder {
      sortedEntries = placedEntries.compactMap { $0 }
      didSort = false
    } else {
      builtEntries.sort { precedesByDisplayOrder($0.presentation, $1.presentation) }
      sortedEntries = builtEntries
      didSort = true
    }

    return BuiltCacheResult(
      cache: PreparedServerCache(
        header: input.header,
        connectionToken: input.connectionToken,
        summariesRevision: input.summariesRevision,
        localeID: localeID,
        foldedServerName: foldedServerName,
        foldedEngine: foldedEngine,
        sortedEntries: sortedEntries,
        filterCounts: counts
      ),
      reusedCount: reusedCount,
      builtCount: builtCount,
      didSort: didSort
    )
  }

  private static func makeSearchRecord(
    for summary: FleetTorrentSummary,
    locale: Locale
  ) -> PreparedSearchRecord {
    PreparedSearchRecord(
      name: summary.name,
      hasNameEvidence: summary.hasNameEvidence,
      allTrackerHosts: summary.allTrackerHosts,
      labels: summary.labels,
      redactedErrorMessage: summary.redactedErrorMessage,
      foldedName: FleetSearchEngine.fold(summary.name, locale: locale),
      foldedHosts: summary.allTrackerHosts.map { FleetSearchEngine.fold($0, locale: locale) },
      foldedLabels: summary.labels.map { FleetSearchEngine.fold($0, locale: locale) },
      foldedError: summary.redactedErrorMessage.map {
        FleetSearchEngine.fold($0, locale: locale)
      } ?? ""
    )
  }

  private static func filterMaskBit(for filter: TorrentFilter) -> UInt8 {
    guard let index = TorrentFilter.mobileCombinedCases.firstIndex(of: filter) else {
      return 0
    }
    return UInt8(1 << index)
  }

  private static func computeFilterMask(for summary: FleetTorrentSummary) -> UInt8 {
    var mask: UInt8 = 0
    for (index, filter) in TorrentFilter.mobileCombinedCases.enumerated()
    where filter.matches(summary) {
      mask |= UInt8(1 << index)
    }
    return mask
  }

  private static func accumulateFilterCounts(_ counts: inout [TorrentFilter: Int], mask: UInt8) {
    for (index, filter) in TorrentFilter.mobileCombinedCases.enumerated()
    where (mask & UInt8(1 << index)) != 0 {
      counts[filter, default: 0] += 1
    }
  }

  private static func emptyFilterCounts() -> [TorrentFilter: Int] {
    var counts: [TorrentFilter: Int] = [:]
    for filter in TorrentFilter.mobileCombinedCases {
      counts[filter] = 0
    }
    return counts
  }

  private static func precedesByDisplayOrder(
    _ lhs: CombinedTransferRowPresentation,
    _ rhs: CombinedTransferRowPresentation
  ) -> Bool {
    if lhs.hasError != rhs.hasError {
      return lhs.hasError && !rhs.hasError
    }
    if lhs.summary.isActive != rhs.summary.isActive {
      return lhs.summary.isActive && !rhs.summary.isActive
    }
    let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    let serverOrder = lhs.serverName.localizedCaseInsensitiveCompare(rhs.serverName)
    if serverOrder != .orderedSame {
      return serverOrder == .orderedAscending
    }
    if lhs.scopedID.id != rhs.scopedID.id {
      return lhs.scopedID.id < rhs.scopedID.id
    }
    return lhs.id < rhs.id
  }

  private static func mergeSortedRowLists(
    _ lists: [[CombinedTransferRowPresentation]]
  ) -> [CombinedTransferRowPresentation] {
    switch lists.count {
    case 0:
      return []
    case 1:
      return lists[0]
    case 2:
      return mergeTwoSortedLists(lists[0], lists[1])
    default:
      var totalCount = 0
      for list in lists {
        totalCount += list.count
      }
      var result: [CombinedTransferRowPresentation] = []
      result.reserveCapacity(totalCount)
      var cursors = Array(repeating: 0, count: lists.count)
      var activeIndices = lists.indices.filter { !lists[$0].isEmpty }

      while !activeIndices.isEmpty {
        var bestPos = 0
        var bestListIdx = activeIndices[0]
        var bestRow = lists[bestListIdx][cursors[bestListIdx]]
        if activeIndices.count > 1 {
          for pos in 1..<activeIndices.count {
            let listIdx = activeIndices[pos]
            let candidate = lists[listIdx][cursors[listIdx]]
            if precedesByDisplayOrder(candidate, bestRow) {
              bestPos = pos
              bestListIdx = listIdx
              bestRow = candidate
            }
          }
        }
        result.append(bestRow)
        let nextCursor = cursors[bestListIdx] + 1
        cursors[bestListIdx] = nextCursor
        if nextCursor >= lists[bestListIdx].count {
          activeIndices.remove(at: bestPos)
        }
      }
      return result
    }
  }

  private static func mergeTwoSortedLists(
    _ lhs: [CombinedTransferRowPresentation],
    _ rhs: [CombinedTransferRowPresentation]
  ) -> [CombinedTransferRowPresentation] {
    var result: [CombinedTransferRowPresentation] = []
    result.reserveCapacity(lhs.count + rhs.count)
    var leftIndex = 0
    var rightIndex = 0
    while leftIndex < lhs.count && rightIndex < rhs.count {
      if precedesByDisplayOrder(lhs[leftIndex], rhs[rightIndex]) {
        result.append(lhs[leftIndex])
        leftIndex += 1
      } else {
        result.append(rhs[rightIndex])
        rightIndex += 1
      }
    }
    if leftIndex < lhs.count {
      result.append(contentsOf: lhs[leftIndex...])
    }
    if rightIndex < rhs.count {
      result.append(contentsOf: rhs[rightIndex...])
    }
    return result
  }
}
