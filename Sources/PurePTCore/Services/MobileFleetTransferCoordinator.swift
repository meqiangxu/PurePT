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
    self.fleetConnectionToken = fleetConnectionToken
  }
}

/// Preformatted, server-scoped row displayed in the combined transfer list.
public struct CombinedTransferRowPresentation: Identifiable, Equatable, Sendable {
  /// Stable composite identifier string.
  public var id: String { scopedID.id }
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
    locale: String = L10n.currentLocale
  ) {
    self.scopedID = ScopedTorrentID(serverID: server.id, torrentID: summary.id)
    self.serverID = server.id
    self.serverName = server.profileName
    self.engine = server.engine
    self.serverHealth = server.health
    self.isServerStale = server.isStale
    self.torrentID = summary.id
    let redactedName = SensitiveTextRedactor.redactTorrentSourceName(
      summary.name,
      isTransferTitle: true
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    self.name =
      (summary.hasNameEvidence && !redactedName.isEmpty)
      ? redactedName
      : L10n.string("Untitled Torrent", locale: locale)
    self.status = summary.status
    self.hasError = summary.hasError
    self.redactedErrorMessage = summary.redactedErrorMessage
    self.stateLabel = summary.status.label
    self.stateSymbolName =
      summary.hasError ? "exclamationmark.triangle.fill" : summary.status.symbolName
    self.progress = summary.percentDone
    self.progressText = Formatters.percent(summary.percentDone)
    self.sizeText = Formatters.compactBytes(summary.totalSize)
    self.rateDownload = summary.rateDownload
    self.rateUpload = summary.rateUpload
    self.downloadRateText = Formatters.compactSpeed(summary.rateDownload)
    self.uploadRateText = Formatters.compactSpeed(summary.rateUpload)
    self.primaryTrackerHost = summary.primaryTrackerHost
    self.labels = summary.labels
    self.summary = summary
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

  /// Per-server health and freshness states ordered consistently with saved servers.
  public private(set) var serverStates: [CombinedServerState] = []
  /// Saturating aggregate telemetry across all servers.
  public private(set) var aggregateSummary: FleetAggregateSummary = .empty
  /// Filtered, sorted, server-scoped rows ready for rendering.
  public private(set) var visibleRows: [CombinedTransferRowPresentation] = []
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

  private struct ServerRecord {
    var saved: SavedServerState
    var lastSnapshot: FleetServerSnapshot?
    var lastKnownSummaries: [FleetTorrentSummary] = []
    var lastSuccessfulUpdatedAt: Date?
    var lastErrorMessage: String?
    var isPolling: Bool = false
    var isStaleByAge: Bool = false
  }

  private let fleetMonitor: FleetMonitor
  private let staleThreshold: TimeInterval
  private let now: @Sendable () -> Date

  private var scopeGeneration: UInt64 = 0
  private var sceneActivity: TransferSceneActivity = .inactive
  private var orderedServerIDs: [UUID] = []
  private var recordsByID: [UUID: ServerRecord] = [:]
  private var lastAcceptedSequenceByProfile: [UUID: UInt64] = [:]
  private var activeRefreshCount: Int = 0
  private var activePollTokensByServer: [UUID: Set<UUID>] = [:]
  private var activeRefreshTaskTokens: [UUID: UUID] = [:]
  private var monitorControlTask: Task<Void, Never>?
  private var activeRefreshTasks: [UUID: Task<Void, Never>] = [:]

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
    if shouldRun {
      Task { @MainActor [weak self] in
        guard let self, self.scopeGeneration == expectedGen, self.isActive else { return }
        await self.refreshAll(forceSessionFetch: true)
      }
    }
  }

  /// Deactivates the combined view, stops all `FleetMonitor` tasks, and drops late responses.
  public func deactivate() {
    scopeGeneration &+= 1
    isActive = false
    cancelActiveRefreshTasks()
    activeRefreshCount = 0
    activePollTokensByServer.removeAll()
    for id in orderedServerIDs {
      recordsByID[id]?.isPolling = false
    }
    isRefreshing = false
    selectedScopedID = nil
    enforcingServerIDs.removeAll()

    enqueueMonitorControl { [fleetMonitor] in
      await fleetMonitor.setOnSnapshotUpdate(nil)
      await fleetMonitor.stopAll()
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
    let invalidatedIDs = syncRecords(with: servers)
    if let selectedScopedID,
      !orderedServerIDs.contains(selectedScopedID.serverID)
        || invalidatedIDs.contains(selectedScopedID.serverID)
    {
      self.selectedScopedID = nil
    }

    let pollableProfiles = pollableProfilesList()
    let shouldRun = sceneActivity == .active && !pollableProfiles.isEmpty
    enqueueMonitorControl { [weak self, fleetMonitor] in
      await fleetMonitor.setOnSnapshotUpdate { [weak self] update in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.applyUpdateIfCurrent(update, expectedGeneration: expectedGen)
        }
      }
      await fleetMonitor.reconcileAll(profiles: pollableProfiles, isRunning: shouldRun)
    }
    rebuildDerivedState()
  }

  /// Forwards app foreground/background transitions to `FleetMonitor`.
  public func setSceneActivity(_ activity: TransferSceneActivity) {
    guard sceneActivity != activity else { return }
    sceneActivity = activity
    guard isActive else { return }

    let paused = activity != .active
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
    guard isActive else { return }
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
    isRefreshing = true
    for profile in targets {
      activePollTokensByServer[profile.id, default: []].insert(pollToken)
      recordsByID[profile.id]?.isPolling = true
    }
    rebuildDerivedState()

    defer {
      activeRefreshCount = max(0, activeRefreshCount - 1)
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
        rebuildDerivedState()
      }
    }

    let controlTask = monitorControlTask
    await controlTask?.value
    guard !Task.isCancelled, isActive, scopeGeneration == expectedGen else { return }

    let updates = await fleetMonitor.pollAllUpdatesOnce(
      profiles: targets,
      forceSessionFetch: forceSessionFetch
    )
    guard !Task.isCancelled, isActive, scopeGeneration == expectedGen else { return }
    for (id, update) in updates where tokensByID[id] == update.connectionToken {
      applyUpdateIfCurrent(update, expectedGeneration: expectedGen)
    }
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
      self.rebuildDerivedState()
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
          self.rebuildDerivedState()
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

      let update = await self.fleetMonitor.pollProfileUpdateOnce(
        targetProfile,
        forceSessionFetch: forceSessionFetch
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
    rebuildDerivedState()
  }

  /// Filters the combined list to a single server UUID, or `nil` for all servers.
  public func setServerFilter(_ serverID: UUID?) {
    if let serverID, !orderedServerIDs.contains(serverID) { return }
    guard serverFilterID != serverID else { return }
    serverFilterID = serverID
    rebuildDerivedState()
  }

  /// Updates the local multi-token search query across combined transfers.
  public func setSearchQuery(_ query: String) {
    guard searchQuery != query else { return }
    searchQuery = query
    rebuildDerivedState()
  }

  /// Resets status filter, server filter, and search query to defaults.
  public func clearFiltersAndSearch() {
    activeFilter = .all
    serverFilterID = nil
    searchQuery = ""
    rebuildDerivedState()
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

  private func pollableProfilesList() -> [ServerProfile] {
    orderedServerIDs.compactMap { id in
      guard let record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
        return nil
      }
      return record.saved.profile
    }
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
          existing.lastSuccessfulUpdatedAt = nil
          existing.lastErrorMessage = nil
          existing.isStaleByAge = false
          existing.isPolling = false
          activeRefreshTasks[saved.id]?.cancel()
          activeRefreshTasks.removeValue(forKey: saved.id)
          activeRefreshTaskTokens.removeValue(forKey: saved.id)
          activePollTokensByServer.removeValue(forKey: saved.id)
          invalidatedIDs.insert(saved.id)
        }
        recordsByID[saved.id] = existing
      } else {
        recordsByID[saved.id] = ServerRecord(saved: saved)
      }
    }
    return invalidatedIDs
  }

  private func applyUpdateIfCurrent(
    _ update: FleetSnapshotUpdate,
    expectedGeneration: UInt64
  ) {
    guard isActive, scopeGeneration == expectedGeneration else { return }
    let id = update.snapshot.id
    guard var record = recordsByID[id], record.saved.credentialLoadWarning == nil else {
      return
    }
    guard record.saved.profile.fleetConnectionToken == update.connectionToken else {
      return
    }
    let lastSequence = lastAcceptedSequenceByProfile[id] ?? 0
    guard update.sequence > lastSequence else {
      return
    }
    lastAcceptedSequenceByProfile[id] = update.sequence

    // Reconciliation emits a placeholder before the first poll. It cannot clear a failure.
    if update.snapshot.health == .connecting, record.lastSnapshot?.health == .error {
      return
    }
    record.lastSnapshot = update.snapshot
    if update.snapshot.isConnected {
      record.lastKnownSummaries = update.snapshot.torrentSummaries
      if let selectedScopedID, selectedScopedID.serverID == id,
        !record.lastKnownSummaries.contains(where: { $0.id == selectedScopedID.torrentID })
      {
        self.selectedScopedID = nil
      }
      record.lastSuccessfulUpdatedAt = update.snapshot.lastUpdatedAt ?? now()
      record.lastErrorMessage = nil
      record.isStaleByAge = false
    } else if update.snapshot.health == .error {
      record.lastErrorMessage = update.snapshot.lastErrorMessage
    }
    recordsByID[id] = record
    let snapshot = update.snapshot
    if let checkedAt = update.safetyUpdatedAt,
      snapshot.health == .error || (snapshot.isConnected && snapshot.isPTSafe != true)
    {
      onSafetyInvalidated?(id, checkedAt)
    }
    rebuildDerivedState()
  }

  private func rebuildDerivedState() {
    guard isActive else {
      viewState = .inactive
      return
    }
    guard !orderedServerIDs.isEmpty else {
      serverStates = []
      aggregateSummary = .empty
      visibleRows = []
      filterCounts = Self.emptyFilterCounts()
      viewState = .noServers
      return
    }

    let localeID = L10n.currentLocale
    let locale = Locale(identifier: localeID)
    var builtStates: [CombinedServerState] = []
    var telemetryList: [FleetServerTelemetry] = []
    builtStates.reserveCapacity(orderedServerIDs.count)
    telemetryList.reserveCapacity(orderedServerIDs.count)

    for id in orderedServerIDs {
      guard let record = recordsByID[id] else { continue }
      let state = buildServerState(from: record)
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
    let stateByID = Dictionary(uniqueKeysWithValues: builtStates.map { ($0.id, $0) })

    // Build snapshots carrying preserved summaries for offline servers marked stale.
    let scopedStates: [CombinedServerState]
    if let serverFilterID {
      scopedStates = builtStates.filter { $0.id == serverFilterID }
    } else {
      scopedStates = builtStates
    }

    var counts = Self.emptyFilterCounts()
    var totalScopedCount = 0
    var snapshotsForSearch: [FleetServerSnapshot] = []
    snapshotsForSearch.reserveCapacity(scopedStates.count)

    for state in scopedStates {
      guard let record = recordsByID[state.id] else { continue }
      let summaries = record.lastKnownSummaries
      totalScopedCount += summaries.count
      for summary in summaries {
        for filter in TorrentFilter.mobileCombinedCases where filter.matches(summary) {
          counts[filter, default: 0] += 1
        }
      }
      snapshotsForSearch.append(
        FleetServerSnapshot(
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
          lastUpdatedAt: state.lastUpdatedAt,
          torrentSummaries: summaries
        )
      )
    }
    filterCounts = counts

    let queryTokens =
      searchQuery
      .components(separatedBy: .whitespacesAndNewlines)
      .map {
        FleetSearchEngine.fold($0.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
      }
      .filter { !$0.isEmpty }

    var matchedRows: [CombinedTransferRowPresentation] = []
    if queryTokens.isEmpty {
      for snapshot in snapshotsForSearch {
        guard let serverState = stateByID[snapshot.id] else { continue }
        for summary in snapshot.torrentSummaries where activeFilter.matches(summary) {
          matchedRows.append(
            CombinedTransferRowPresentation(
              summary: summary,
              server: serverState,
              locale: localeID
            )
          )
        }
      }
    } else {
      for snapshot in snapshotsForSearch {
        guard let serverState = stateByID[snapshot.id] else { continue }
        let foldedServerName = FleetSearchEngine.fold(serverState.profileName, locale: locale)
        let foldedEngine = FleetSearchEngine.fold(serverState.engine.displayName, locale: locale)
        let remainingTokens = queryTokens.filter { token in
          !foldedServerName.contains(token) && !foldedEngine.contains(token)
        }
        let filteredSummaries = snapshot.torrentSummaries.filter { activeFilter.matches($0) }
        guard !filteredSummaries.isEmpty else { continue }
        if remainingTokens.isEmpty {
          for summary in filteredSummaries {
            matchedRows.append(
              CombinedTransferRowPresentation(
                summary: summary,
                server: serverState,
                locale: localeID
              )
            )
          }
        } else {
          let filteredSnapshot = FleetServerSnapshot(
            id: snapshot.id,
            profileName: snapshot.profileName,
            displayAddress: snapshot.displayAddress,
            engine: snapshot.engine,
            isSelected: false,
            isMonitoringEnabled: snapshot.isMonitoringEnabled,
            health: snapshot.health,
            isConnected: snapshot.isConnected,
            downloadSpeed: snapshot.downloadSpeed,
            uploadSpeed: snapshot.uploadSpeed,
            activeTorrentCount: snapshot.activeTorrentCount,
            totalTorrentCount: snapshot.totalTorrentCount,
            errorTorrentCount: snapshot.errorTorrentCount,
            isPTSafe: snapshot.isPTSafe,
            unsafeProtocols: snapshot.unsafeProtocols,
            lastErrorMessage: snapshot.lastErrorMessage,
            lastUpdatedAt: snapshot.lastUpdatedAt,
            torrentSummaries: filteredSummaries
          )
          let hits = FleetSearchEngine.search(
            query: remainingTokens.joined(separator: " "),
            in: [filteredSnapshot],
            limit: max(100, filteredSummaries.count),
            locale: locale
          )
          for hit in hits {
            matchedRows.append(
              CombinedTransferRowPresentation(
                summary: hit.torrent,
                server: serverState,
                locale: localeID
              )
            )
          }
        }
      }
    }

    matchedRows.sort { lhs, rhs in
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
      return lhs.scopedID.id < rhs.scopedID.id
    }

    visibleRows = matchedRows

    let scopedServer = serverFilterID.flatMap { stateByID[$0] }
    let anyConnected = scopedStates.contains(where: \.isConnected)
    let anyConnecting = scopedStates.contains(where: { $0.health == .connecting })
    if !matchedRows.isEmpty {
      viewState = .populated
    } else if totalScopedCount > 0 {
      viewState = .noResults(totalCount: totalScopedCount)
    } else if anyConnecting && !anyConnected {
      viewState = .loading
    } else if !anyConnected {
      let fallbackMessage: String
      if let scopedServer, scopedStates.count == 1 {
        fallbackMessage = L10n.format("%@ is currently offline.", scopedServer.profileName)
      } else {
        fallbackMessage = L10n.string("All configured servers are currently offline.")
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
      viewState = .allOffline(message: offlineMessage)
    } else {
      viewState = .empty
    }
  }

  private func buildServerState(from record: ServerRecord) -> CombinedServerState {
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
        errorTorrentCount: record.lastKnownSummaries.filter(\.hasError).count,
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
          message: errorMessage ?? L10n.string("Unable to connect to server."),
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
        ? (snapshot?.errorTorrentCount ?? summaries.filter(\.hasError).count)
        : summaries.filter(\.hasError).count,
      isPTSafe: isConnected ? snapshot?.isPTSafe : nil,
      unsafeProtocols: isConnected ? (snapshot?.unsafeProtocols ?? []) : [],
      lastErrorMessage: errorMessage,
      credentialLoadWarning: nil,
      lastUpdatedAt: record.lastSuccessfulUpdatedAt,
      isPolling: record.isPolling,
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
