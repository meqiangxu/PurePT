import AppKit
import Foundation
import OSLog
import Observation
import PurePTCore
import SwiftUI

@Observable
@MainActor
final class AppState {
  typealias ReclaimReportRequestKey = PurePT.ReclaimReportRequestKey

  // MARK: - Domain-Scoped Coordinators & Profile-Bound Executor

  @ObservationIgnored let rpcExecutor = ProfileBoundRPCExecutor()
  @ObservationIgnored let updateDiagnostics: UpdateDiagnosticsStore
  @ObservationIgnored let rssWatcher: RSSWatcherCoordinator
  @ObservationIgnored let watchFolder: WatchFolderCoordinator
  @ObservationIgnored let notificationsPush = NotificationPushStore()
  @ObservationIgnored let fleetBridge: FleetBridgeStore
  @ObservationIgnored let removalReclaimer = RemovalReclaimerStore()
  var endpointRecordsByProfileID: [UUID: [UUID: ServerEndpointConnectionRecord]] = [:]
  var pendingEndpointConfirmations: [UUID: ServerEndpointSwitchConfirmationRequest] = [:]
  var isProbingEndpointsForProfileID: Set<UUID> = []
  @ObservationIgnored var endpointConfigRevisionByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored var serverIdentitiesByProfileID: [UUID: ServerIdentitySnapshot] = [:]
  @ObservationIgnored var endpointFailoverPolicy = EndpointFailoverPolicy()
  @ObservationIgnored
  var endpointFailoverSleepHandler: @Sendable (TimeInterval) async throws -> Void = {
    try await Task.sleep(for: .seconds($0))
  }

  // MARK: - Persisted Settings

  var profiles: [ServerProfile] {
    didSet {
      advanceEndpointConfigRevisions(from: oldValue, to: profiles)
      if !isApplyingSettingsRestore && !isCommittingConnectionImport {
        holdChangedTrackerDestinations(previousServers: oldValue)
        persistProfiles()
      }
      rebuildProfilesByID()
      discardInvalidWatchImports()
      syncFleetTelemetryCaches()
      fleetSearchRevision &+= 1
    }
  }

  var selectedProfileID: UUID {
    didSet {
      userDefaults.set(selectedProfileID.uuidString, forKey: Keys.selectedProfileID)
      syncFleetTelemetryCaches()
      fleetSearchRevision &+= 1
    }
  }

  nonisolated static let defaultPollingInterval: Double =
    PollingBackoffPolicy.defaultPollingInterval
  nonisolated static let minPollingInterval: Double = PollingBackoffPolicy.minPollingInterval
  nonisolated static let maxPollingInterval: Double = PollingBackoffPolicy.maxPollingInterval

  nonisolated static func sanitizePollingInterval(_ interval: Double) -> Double {
    PollingBackoffPolicy.sanitizePollingInterval(interval)
  }

  nonisolated static func pollingSleepNanoseconds(for delay: TimeInterval) -> UInt64 {
    let safeDelay = PollingBackoffPolicy.sanitizePollingInterval(delay)
    return UInt64((safeDelay * 1_000_000_000).rounded())
  }

  var pollingInterval: Double {
    didSet {
      let sanitized = Self.sanitizePollingInterval(pollingInterval)
      if pollingInterval != sanitized {
        pollingInterval = sanitized
        return
      }
      userDefaults.set(pollingInterval, forKey: Keys.pollingInterval)
    }
  }

  var pausePollingInBackground: Bool {
    didSet {
      userDefaults.set(pausePollingInBackground, forKey: Keys.pausePollingInBackground)
      let shouldPause = pausePollingInBackground && !isAppActive
      enqueueFleetControl { monitor in
        await monitor.setPausedInBackground(shouldPause)
      }
    }
  }

  var fleetPollingInterval: Double {
    didSet {
      let sanitized = FleetMonitor.sanitizePollingInterval(fleetPollingInterval)
      if sanitized != fleetPollingInterval {
        fleetPollingInterval = sanitized
        return
      }
      userDefaults.set(fleetPollingInterval, forKey: Keys.fleetPollingInterval)
      enqueueFleetControl { monitor in
        await monitor.updatePollingInterval(sanitized)
      }
    }
  }

  @ObservationIgnored var isApplyingSettingsRestore = false
  @ObservationIgnored var isCommittingConnectionImport = false

  var ptSafeModeEnabled: Bool {
    didSet {
      userDefaults.set(ptSafeModeEnabled, forKey: Keys.ptSafeModeEnabled)
      guard !isApplyingSettingsRestore, connectionState.isConnected else { return }
      if ptSafeModeEnabled {
        Task {
          if await enforcePTSafeModeIfNeeded(announceIfChanged: true) {
            await flushPendingAutoAddTorrentsIfNeeded()
          }
        }
      } else {
        Task {
          await flushPendingAutoAddTorrentsIfNeeded()
        }
      }
    }
  }

  var confirmBeforeDelete: Bool {
    didSet {
      userDefaults.set(confirmBeforeDelete, forKey: Keys.confirmBeforeDelete)
    }
  }

  var hitAndRunPolicy: HitAndRunPolicy {
    didSet {
      persistHitAndRunPolicy()
      if hitAndRunPolicy != oldValue {
        if !isApplyingTemplatePolicyMutation {
          lastHitAndRunPolicyBackup = nil
        }
        cachedReclaimReport = nil
        cancelActiveReclaimReportBuild()
        rebuildHitAndRunEvaluations()
        invalidateFilteredTorrentsCache()
        syncStructuralSummaryCaches()
        reconcileInspectedSelection()
        pushEventTracker.rebaselineHitAndRunStatuses(
          torrents,
          policy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles
        )
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
    }
  }

  /// Snapshot of the previous H&R policy before the most recent template import for recovery.
  var lastHitAndRunPolicyBackup: HitAndRunPolicy?
  /// True while applying or reverting a template import so `didSet` keeps the active backup.
  @ObservationIgnored var isApplyingTemplatePolicyMutation = false

  var trackerProfilesUnreadable = false
  var trackerProfiles: [TrackerProfile] {
    didSet {
      if trackerProfiles != oldValue {
        trackerProfilesRevision &+= 1
        reclaimInputsRevision &+= 1
        cachedReclaimReport = nil
        cancelActiveReclaimReportBuild()
        rebuildHitAndRunEvaluations()
        invalidateFilteredTorrentsCache()
        syncStructuralSummaryCaches()
        reconcileInspectedSelection()
        pushEventTracker.rebaselineHitAndRunStatuses(
          torrents,
          policy: hitAndRunPolicy,
          trackerProfiles: trackerProfiles
        )
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
    }
  }

  var reclaimCriteria: ReclaimCriteria {
    didSet {
      persistReclaimCriteria()
      if reclaimCriteria != oldValue {
        cachedReclaimReport = nil
        cancelActiveReclaimReportBuild()
      }
    }
  }

  var watchFolderSettings: WatchFolderSettings {
    get { watchFolder.watchFolderSettings }
    set {
      let oldValue = watchFolder.watchFolderSettings
      watchFolder.watchFolderSettings = newValue
      persistWatchFolderSettings()
      if newValue != oldValue {
        reconcileWatchFolderMonitor()
      }
    }
  }

  var notificationSettings: NotificationSettings {
    didSet {
      persistNotificationSettings()
      if !isApplyingSettingsRestore && notificationSettings.isEnabled && !oldValue.isEnabled {
        Task { _ = await requestNotificationAuthorization() }
      }
    }
  }

  var pushNotificationSettings: PushNotificationSettings {
    didSet {
      persistPushNotificationSettings()
      if !pushNotificationSettings.hasActiveDeliveryTarget {
        pushEventTracker.resetActiveServerBaseline()
      }
    }
  }

  var pushTestResultsByChannelID: [UUID: PushDeliveryResult] {
    get { notificationsPush.pushTestResultsByChannelID }
    set { notificationsPush.pushTestResultsByChannelID = newValue }
  }
  var pushTestingChannelIDs: Set<UUID> {
    get { notificationsPush.pushTestingChannelIDs }
    set { notificationsPush.pushTestingChannelIDs = newValue }
  }
  var lastPushDeliveryError: String? {
    get { notificationsPush.lastPushDeliveryError }
    set { notificationsPush.lastPushDeliveryError = newValue }
  }
  var pushCredentialFailures: [UUID: KeychainAccessFailure] {
    get { notificationsPush.pushCredentialFailures }
    set { notificationsPush.pushCredentialFailures = newValue }
  }
  var rssCredentialFailures: [UUID: KeychainAccessFailure] {
    get { rssWatcher.rssCredentialFailures }
    set { rssWatcher.rssCredentialFailures = newValue }
  }
  var isKeychainRecoverySheetPresented: Bool = false
  var hasKeychainRecoveryIssues: Bool {
    !serverCredentialFailures.isEmpty
      || !rssCredentialFailures.isEmpty
      || !pushCredentialFailures.isEmpty
  }
  var keychainRecoveryIssueCount: Int {
    serverCredentialFailures.count + rssCredentialFailures.count + pushCredentialFailures.count
  }

  var trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy {
    didSet {
      persistTrackerQuotaAlertPolicy()
      if trackerQuotaAlertPolicy != oldValue {
        quotaAlertsNeedsRecompute = true
        _ = recomputeQuotaAlerts(deliverNotifications: false)
      }
    }
  }

  var transferHistory: ServerTransferHistory = .empty
  var activeQuotaAlerts: [TrackerQuotaAlert] {
    get { notificationsPush.activeQuotaAlerts }
    set { notificationsPush.activeQuotaAlerts = newValue }
  }

  var menuBarDisplayMode: MenuBarDisplayMode {
    didSet {
      userDefaults.set(menuBarDisplayMode.rawValue, forKey: Keys.menuBarDisplayMode)
    }
  }

  var appearanceMode: AppAppearanceMode {
    didSet {
      userDefaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
      syncAppearance()
    }
  }

  var languageMode: AppLanguageMode {
    didSet {
      userDefaults.set(languageMode.rawValue, forKey: Keys.languageMode)
      let didChange = languageMode != oldValue
      if didChange {
        torrentSearchIndex.invalidate()
        invalidateFilteredTorrentsCache()
        fleetSearchRevision &+= 1
      }
      syncLanguage(syncAppleLanguages: didChange)
      if didChange {
        syncSelectionAndFilterSummaryCaches()
      }
    }
  }

  var isSidebarSparklineExpanded: Bool {
    didSet {
      userDefaults.set(isSidebarSparklineExpanded, forKey: Keys.isSidebarSparklineExpanded)
    }
  }

  var torrentViewMode: TorrentViewMode {
    didSet {
      userDefaults.set(torrentViewMode.rawValue, forKey: Keys.torrentViewMode)
    }
  }

  var cardDensity: CardDensity {
    didSet {
      userDefaults.set(cardDensity.rawValue, forKey: Keys.cardDensity)
    }
  }

  var dockBadgeMode: DockBadgeMode {
    didSet {
      userDefaults.set(dockBadgeMode.rawValue, forKey: Keys.dockBadgeMode)
      syncDockTile()
    }
  }

  var tableColumnCustomization: TableColumnCustomization<Torrent> {
    didSet {
      persistTableColumnCustomization()
    }
  }

  // MARK: - Live Daemon State

  var connectionState: ConnectionState = .connecting {
    didSet {
      if connectionState != oldValue {
        syncFleetTelemetryCaches()
      }
    }
  }
  var torrents: [Torrent] = [] {
    didSet {
      // Reference `untrackedTorrents` rather than `oldValue` so Swift does not retain a hidden
      // copy-on-write snapshot before `&_torrents` inout mutations.
      if !suppressTorrentsDidSetRebuild {
        rebuildTorrentIndexesAndDerivedCaches(previous: untrackedTorrents)
      }
    }
  }

  /// Applies a pre-validated sparse delta plan to backing torrent storage in place without
  /// triggering `@Observable` write notifications on no-op deltas.
  ///
  /// Must be called only at commit time after cancellation/epoch/generation checks succeed.
  func applySparseInPlaceTorrentUpdate(
    plan: SparseTorrentDeltaPlan
  ) -> TorrentDeltaMergeResult? {
    suppressTorrentsDidSetRebuild = true
    untrackedTorrents = []
    let result = TorrentDeltaMerger.applySparseInPlaceUpdate(
      current: &_torrents,
      plan: plan,
      identityIndex: &torrentDeltaIdentityIndex
    )
    untrackedTorrents = _torrents
    suppressTorrentsDidSetRebuild = false
    return result
  }
  var sessionStats: SessionStats? {
    didSet {
      if sessionStats != oldValue {
        cachedSeedingAnalytics = nil
        syncFleetTelemetryCaches()
      }
    }
  }
  @ObservationIgnored var lastWidgetSessionCheckAt: Date?
  var sessionConfig: SessionConfig? {
    didSet {
      lastWidgetSessionCheckAt = sessionConfig == nil ? nil : nowProvider()
      if sessionConfig != oldValue {
        syncFleetTelemetryCaches()
      }
    }
  }
  var portReachability: PortReachability = .unknown
  var lastPortTestedAt: Date?
  var selectedTorrentFiles: [TorrentFile] = []
  var selectedTorrentFileStats: [TorrentFileStat] = []
  var selectedTorrentFilesID: TorrentID?
  var selectedTorrentFilesIdentityKey: String?
  var isLoadingSelectedTorrentFiles: Bool = false
  var selectedTorrentPeers: [TorrentPeer] = []
  var selectedTorrentPeersIdentityKey: String?
  var selectedTorrentPieceMap: TorrentPieceMap?
  var selectedTorrentPieceMapIdentityKey: String?
  var isLoadingSelectedTorrentPieceMap: Bool = false
  var currentBackoffDelay: TimeInterval?
  var localDaemonStatus: DaemonManager.LocalDaemonStatus = .unknown
  var isStartingLocalDaemon: Bool = false
  var isRefreshing: Bool = false
  var pendingActionTorrentIDs: Set<TorrentID> = []
  var lastUpdatedAt: Date?
  var relativeDateReferenceMinute: Date = AppState.quantizedMinuteDate(Date())
  var globalThroughputHistory = ThroughputRingBuffer()
  var inspectedTorrentThroughputHistory = ThroughputRingBuffer()
  var inspectedTorrentHistoryID: TorrentID?
  var inspectedTorrentHistoryIdentityKey: String?

  // MARK: - UI State

  var sidebarFilter: SidebarFilter = .status(.all) {
    didSet {
      if sidebarFilter != oldValue {
        if !isApplyingHitAndRunForecastFilter {
          hitAndRunForecastFilterBucket = nil
          hitAndRunForecastFilterIDs = nil
        }
        if !isApplyingAskPurePTFilter {
          askPurePTFilterState = nil
        }
        pendingJumpTarget = nil
        isFleetOverviewActive = false
        invalidateFilteredTorrentsCache()
        syncSelectionAndFilterSummaryCaches()
        updateFrozenSortOrder(forceRecompute: true)
        clearKeyboardScrollTargetIfHidden()
        reconcileInspectedSelection()
      }
    }
  }

  // Fleet bridge forwards
  var isFleetOverviewActive: Bool {
    get { fleetBridge.isFleetOverviewActive }
    set { fleetBridge.isFleetOverviewActive = newValue }
  }
  var fleetOverviewTab: FleetOverviewTab {
    get { fleetBridge.fleetOverviewTab }
    set { fleetBridge.fleetOverviewTab = newValue }
  }
  var isQuickSwitcherPresented: Bool {
    get { fleetBridge.isQuickSwitcherPresented }
    set { fleetBridge.isQuickSwitcherPresented = newValue }
  }
  var isRefreshingFleet: Bool {
    get { fleetBridge.isRefreshingFleet }
    set { fleetBridge.isRefreshingFleet = newValue }
  }
  var backgroundFleetSnapshots: [UUID: FleetServerSnapshot] {
    get { fleetBridge.backgroundFleetSnapshots }
    set {
      let oldValue = fleetBridge.backgroundFleetSnapshots
      fleetBridge.backgroundFleetSnapshots = newValue
      if newValue != oldValue {
        for removedID in oldValue.keys where newValue[removedID] == nil {
          fleetBridge.backgroundFleetActiveEndpoints.removeValue(forKey: removedID)
          fleetBridge.backgroundFleetMonitorGenerations.removeValue(forKey: removedID)
        }
        syncFleetTelemetryCaches()
        fleetSearchRevision &+= 1
        if !fleetBridge.backgroundFleetSnapshotObserversForTesting.isEmpty {
          let observers = Array(fleetBridge.backgroundFleetSnapshotObserversForTesting.values)
          for (profileID, snapshot) in newValue where oldValue[profileID] != snapshot {
            for observer in observers {
              observer(profileID, snapshot)
            }
          }
        }
      }
    }
  }
  var activeServerTelemetry: FleetServerTelemetry {
    get { fleetBridge.activeServerTelemetry }
    set { fleetBridge.activeServerTelemetry = newValue }
  }
  var fleetConnectionCounts: FleetConnectionCounts {
    get { fleetBridge.fleetConnectionCounts }
    set { fleetBridge.fleetConnectionCounts = newValue }
  }
  var fleetSearchRevision: UInt64 {
    get { fleetBridge.fleetSearchRevision }
    set { fleetBridge.fleetSearchRevision = newValue }
  }
  var fleetActivityRevision: UInt64 {
    get { fleetBridge.fleetActivityRevision }
    set { fleetBridge.fleetActivityRevision = newValue }
  }
  var fleetBrowserRevision: UInt64 {
    get { fleetBridge.fleetBrowserRevision }
    set { fleetBridge.fleetBrowserRevision = newValue }
  }
  var fleetBrowserRateRevision: UInt64 {
    get { fleetBridge.fleetBrowserRateRevision }
    set { fleetBridge.fleetBrowserRateRevision = newValue }
  }
  var trackerProfilesRevision: UInt64 {
    get { fleetBridge.trackerProfilesRevision }
    set { fleetBridge.trackerProfilesRevision = newValue }
  }
  var pendingJumpTarget: PendingFleetJumpTarget? {
    get { fleetBridge.pendingJumpTarget }
    set { fleetBridge.pendingJumpTarget = newValue }
  }
  var cachedActiveFleetSummaries: [FleetTorrentSummary]? {
    get { fleetBridge.cachedActiveFleetSummaries }
    set { fleetBridge.cachedActiveFleetSummaries = newValue }
  }
  var activeFleetSummariesGeneration: UInt64 {
    get { fleetBridge.activeFleetSummariesGeneration }
    set { fleetBridge.activeFleetSummariesGeneration = newValue }
  }
  var activeFleetSummaryBuildCountForTesting: Int {
    get { fleetBridge.activeFleetSummaryBuildCountForTesting }
    set { fleetBridge.activeFleetSummaryBuildCountForTesting = newValue }
  }
  var lastAppliedFleetSequenceByProfileID: [UUID: UInt64] {
    get { fleetBridge.lastAppliedFleetSequenceByProfileID }
    set { fleetBridge.lastAppliedFleetSequenceByProfileID = newValue }
  }
  var lastAppliedFleetGenerationByProfileID: [UUID: UInt64] {
    get { fleetBridge.lastAppliedFleetGenerationByProfileID }
    set { fleetBridge.lastAppliedFleetGenerationByProfileID = newValue }
  }
  var minAcceptedFleetGenerationByProfileID: [UUID: UInt64] {
    get { fleetBridge.minAcceptedFleetGenerationByProfileID }
    set { fleetBridge.minAcceptedFleetGenerationByProfileID = newValue }
  }
  var pendingFleetResetProfileIDs: Set<UUID> {
    get { fleetBridge.pendingFleetResetProfileIDs }
    set { fleetBridge.pendingFleetResetProfileIDs = newValue }
  }
  var fleetProfileGenerationByID: [UUID: UInt64] {
    get { fleetBridge.fleetProfileGenerationByID }
    set { fleetBridge.fleetProfileGenerationByID = newValue }
  }
  var fleetProfileTokenByID: [UUID: String] {
    get { fleetBridge.fleetProfileTokenByID }
    set { fleetBridge.fleetProfileTokenByID = newValue }
  }
  var fleetSessionRotationByID: [UUID: Int] {
    get { fleetBridge.fleetSessionRotationByID }
    set { fleetBridge.fleetSessionRotationByID = newValue }
  }
  var lastSuccessfulRefreshAt: Date? {
    get { fleetBridge.lastSuccessfulRefreshAt }
    set { fleetBridge.lastSuccessfulRefreshAt = newValue }
  }
  var fleetMonitor: FleetMonitor { fleetBridge.fleetMonitor }
  var fleetControlTask: Task<Void, Never>? {
    get { fleetBridge.fleetControlTask }
    set { fleetBridge.fleetControlTask = newValue }
  }
  var hasConfiguredFleetMonitorCallback: Bool {
    get { fleetBridge.hasConfiguredFleetMonitorCallback }
    set { fleetBridge.hasConfiguredFleetMonitorCallback = newValue }
  }

  @ObservationIgnored var profilesByID: [UUID: ServerProfile] = [:]

  var selectedFilter: TorrentFilter {
    get {
      if case .status(let filter) = sidebarFilter { return filter }
      return .all
    }
    set {
      sidebarFilter = .status(newValue)
    }
  }
  var searchQuery: String = "" {
    didSet {
      if searchQuery != oldValue {
        pendingJumpTarget = nil
        invalidateFilteredTorrentsCache()
        syncSelectionAndFilterSummaryCaches()
        updateFrozenSortOrder(forceRecompute: true)
        clearKeyboardScrollTargetIfHidden()
        reconcileInspectedSelection()
      }
    }
  }
  var sortOption: TorrentSortOption = .addedDate {
    didSet {
      if sortOption != oldValue {
        invalidateFilteredTorrentsCache()
        updateFrozenSortOrder(forceRecompute: true)
      }
    }
  }
  var sortAscending: Bool = false {
    didSet {
      if sortAscending != oldValue {
        invalidateFilteredTorrentsCache()
        updateFrozenSortOrder(forceRecompute: true)
      }
    }
  }

  var isTorrentListHovered: Bool = false
  var isTorrentContextMenuOpen: Bool = false
  @ObservationIgnored var frozenTorrentOrderKeys: [FrozenTorrentRowKey]?
  @ObservationIgnored var lastInspectedTorrentID: TorrentID?
  @ObservationIgnored var lastInspectedTorrentIdentityKey: String?
  var contextMenuHighlightedTorrentID: TorrentID?
  var searchFocusRequestID: Int = 0
  var isSearchFieldFocused: Bool = false
  var searchDismissGeneration: Int = 0
  @ObservationIgnored
  let selectionObservationStore = TorrentSelectionObservationStore()

  func rowSelectionState(for torrentID: TorrentID) -> TorrentRowSelectionState {
    selectionObservationStore.state(for: torrentID)
  }

  static func quantizedMinuteDate(_ date: Date) -> Date {
    let seconds = floor(date.timeIntervalSince1970 / 60.0) * 60.0
    return Date(timeIntervalSince1970: seconds)
  }

  var selectedLabelsRevision: UInt64 = 0
  @ObservationIgnored var cachedSelectedLabelIndex: BatchLabelIndex?

  func invalidateSelectedLabelsCache() {
    cachedSelectedLabelIndex = nil
    selectedLabelsRevision &+= 1
  }

  var selectedTorrentIDs: Set<TorrentID> = [] {
    didSet {
      cachedSelectedTorrents = nil
      if oldValue != selectedTorrentIDs {
        invalidateSelectedLabelsCache()
      }
      selectionObservationStore.updateSelection(oldValue: oldValue, newValue: selectedTorrentIDs)
      syncSelectionAndFilterSummaryCaches()
      reconcileInspectedSelection()
      if selectedTorrents.isEmpty {
        selectionAnchorID = nil
        selectionFocusID = nil
      } else if selectedTorrentIDs.count == 1, let singleID = selectedTorrentIDs.first {
        selectionAnchorID = singleID
        selectionFocusID = singleID
      } else {
        let added = selectedTorrentIDs.subtracting(oldValue)
        if let anchor = selectionAnchorID, !selectedTorrentIDs.contains(anchor) {
          selectionAnchorID =
            filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
        }
        if added.count == 1, let newlyAdded = added.first {
          selectionFocusID = newlyAdded
        } else if selectionFocusID == nil
          || !(selectionFocusID.map(selectedTorrentIDs.contains) ?? false)
        {
          let orderedSelected = filteredTorrents.map(\.id).filter {
            selectedTorrentIDs.contains($0)
          }
          if let anchor = selectionAnchorID,
            let anchorIdx = orderedSelected.firstIndex(of: anchor)
          {
            let firstDist = anchorIdx
            let lastDist = orderedSelected.count - 1 - anchorIdx
            selectionFocusID = lastDist >= firstDist ? orderedSelected.last : orderedSelected.first
          } else {
            selectionFocusID = orderedSelected.first
          }
        }
      }
    }
  }
  var selectionAnchorID: TorrentID?
  var selectionFocusID: TorrentID?
  var keyboardScrollRequest: KeyboardScrollRequest?
  @ObservationIgnored var keyboardScrollToken: UInt64 = 0

  var keyboardScrollTargetID: TorrentID? {
    keyboardScrollRequest?.torrentID
  }
  var selectedTorrentID: TorrentID? {
    get {
      let visible = selectedTorrents
      return visible.count == 1 ? visible.first?.id : nil
    }
    set {
      if let id = newValue {
        selectedTorrentIDs = [id]
        selectionAnchorID = id
        selectionFocusID = id
      } else {
        selectedTorrentIDs = []
        selectionAnchorID = nil
        selectionFocusID = nil
      }
    }
  }
  var isInspectorPresented: Bool = false {
    didSet {
      guard isInspectorPresented != oldValue else { return }
      userDefaults.set(isInspectorPresented, forKey: Keys.isInspectorPresented)
      if isInspectorPresented {
        if selectedTorrentID != nil {
          scheduleSelectedTorrentInspectorDetailsRefresh()
        }
      } else {
        cancelInFlightInspectorDetailsRefresh()
      }
    }
  }
  var selectedInspectorTab: InspectorTab = .overview {
    didSet {
      guard selectedInspectorTab != oldValue else { return }
      userDefaults.set(selectedInspectorTab.rawValue, forKey: Keys.selectedInspectorTab)
    }
  }
  var isSidebarTrackersExpanded: Bool = true {
    didSet {
      guard isSidebarTrackersExpanded != oldValue else { return }
      userDefaults.set(isSidebarTrackersExpanded, forKey: Keys.isSidebarTrackersExpanded)
    }
  }
  var isSidebarLabelsExpanded: Bool = true {
    didSet {
      guard isSidebarLabelsExpanded != oldValue else { return }
      userDefaults.set(isSidebarLabelsExpanded, forKey: Keys.isSidebarLabelsExpanded)
    }
  }
  var isOnboardingPresented: Bool = false
  var hasCompletedOnboarding: Bool {
    didSet {
      userDefaults.set(hasCompletedOnboarding, forKey: Keys.hasCompletedOnboarding)
    }
  }
  var launchAtLoginStatus: LaunchAtLoginStatus = .unavailable
  var isLaunchAtLoginEnabled: Bool { launchAtLoginStatus.isEnabled }

  // Watch folder & add-torrent forwards
  var isAddTorrentSheetPresented: Bool {
    get { watchFolder.isAddTorrentSheetPresented }
    set { watchFolder.isAddTorrentSheetPresented = newValue }
  }
  var pendingTorrentFileURL: URL? {
    get { watchFolder.pendingTorrentFileURL }
    set { watchFolder.pendingTorrentFileURL = newValue }
  }
  var pendingTorrentFromWatchFolder: Bool {
    get { watchFolder.pendingTorrentFromWatchFolder }
    set { watchFolder.pendingTorrentFromWatchFolder = newValue }
  }
  var pendingMagnetURL: String? {
    get { watchFolder.pendingMagnetURL }
    set { watchFolder.pendingMagnetURL = newValue }
  }
  var pendingAddTorrentPrefill: AddTorrentURLPrefill? {
    get { watchFolder.pendingAddTorrentPrefill }
    set { watchFolder.pendingAddTorrentPrefill = newValue }
  }
  var watchFolderStatus: WatchFolderStatus {
    get { watchFolder.watchFolderStatus }
    set { watchFolder.watchFolderStatus = newValue }
  }
  var watchFolderMonitor: WatchFolderMonitor { watchFolder.watchFolderMonitor }
  var queuedAddTorrentRequests: [QueuedAddTorrentSource] {
    get { watchFolder.queuedAddTorrentRequests }
    set { watchFolder.queuedAddTorrentRequests = newValue }
  }
  var pendingWatchImports: [PendingWatchImport] {
    get { watchFolder.pendingWatchImports }
    set { watchFolder.pendingWatchImports = newValue }
  }
  var heldWatchImports: [HeldWatchImport] {
    get { watchFolder.heldWatchImports }
    set { watchFolder.heldWatchImports = newValue }
  }
  var activeHeldWatchImportIDs: Set<UUID> {
    get { watchFolder.activeHeldWatchImportIDs }
    set { watchFolder.activeHeldWatchImportIDs = newValue }
  }
  var isFlushingPendingAutoAdds: Bool {
    get { watchFolder.isFlushingPendingAutoAdds }
    set { watchFolder.isFlushingPendingAutoAdds = newValue }
  }
  var watchFolderGeneration: Int {
    get { watchFolder.watchFolderGeneration }
    set { watchFolder.watchFolderGeneration = newValue }
  }
  var lastConfiguredWatchFolderPath: String? {
    get { watchFolder.lastConfiguredWatchFolderPath }
    set { watchFolder.lastConfiguredWatchFolderPath = newValue }
  }

  // Notifications & push forwards
  var notificationAuthorizationState: NotificationAuthorizationState {
    get { notificationsPush.notificationAuthorizationState }
    set { notificationsPush.notificationAuthorizationState = newValue }
  }
  var notificationTracker: NotificationEventTracker {
    get { notificationsPush.notificationTracker }
    set { notificationsPush.notificationTracker = newValue }
  }
  var pushEventTracker: PushNotificationEventTracker {
    get { notificationsPush.pushEventTracker }
    set { notificationsPush.pushEventTracker = newValue }
  }
  var lastDiskSpaceAlertCheckAt: Date? {
    get { notificationsPush.lastDiskSpaceAlertCheckAt }
    set { notificationsPush.lastDiskSpaceAlertCheckAt = newValue }
  }
  var diskSpaceCheckTask: Task<Void, Never>? {
    get { notificationsPush.diskSpaceCheckTask }
    set { notificationsPush.diskSpaceCheckTask = newValue }
  }
  var diskSpaceCheckToken: UUID? {
    get { notificationsPush.diskSpaceCheckToken }
    set { notificationsPush.diskSpaceCheckToken = newValue }
  }
  var activePushDispatchTasks: [UUID: Task<Void, Never>] {
    get { notificationsPush.activePushDispatchTasks }
    set { notificationsPush.activePushDispatchTasks = newValue }
  }
  var lastQuotaAlertsRecomputedAt: Date? {
    get { notificationsPush.lastQuotaAlertsRecomputedAt }
    set { notificationsPush.lastQuotaAlertsRecomputedAt = newValue }
  }
  var quotaAlertsDeferredByCooldown: Bool {
    get { notificationsPush.quotaAlertsDeferredByCooldown }
    set { notificationsPush.quotaAlertsDeferredByCooldown = newValue }
  }
  var quotaAlertsNeedsRecompute: Bool {
    get { notificationsPush.quotaAlertsNeedsRecompute }
    set { notificationsPush.quotaAlertsNeedsRecompute = newValue }
  }

  // Removal & disk reclaimer forwards
  var pendingRemoval: PendingRemovalRequest? {
    get { removalReclaimer.pendingRemoval }
    set { removalReclaimer.pendingRemoval = newValue }
  }
  var torrentPendingRemoval: Torrent? {
    get {
      guard let pendingRemoval,
        pendingRemoval.torrentIDs.count == 1,
        let id = pendingRemoval.torrentIDs.first
      else {
        return nil
      }
      return torrentsByID[id]
    }
    set {
      if let torrent = newValue {
        pendingRemoval = PendingRemovalRequest(torrentIDs: [torrent.id])
      } else {
        pendingRemoval = nil
      }
    }
  }
  var pendingPauseConfirmation: PendingPauseConfirmation? {
    get { removalReclaimer.pendingPauseConfirmation }
    set { removalReclaimer.pendingPauseConfirmation = newValue }
  }
  var isDiskReclaimerPresented: Bool {
    get { removalReclaimer.isDiskReclaimerPresented }
    set { removalReclaimer.isDiskReclaimerPresented = newValue }
  }
  var isHitAndRunForecastPresented = false
  var hitAndRunForecastFilterBucket: HitAndRunForecastBucket?
  var hitAndRunForecastFilterIDs: Set<TorrentID>?
  @ObservationIgnored var isApplyingHitAndRunForecastFilter = false
  var isAskPurePTSheetPresented = false
  var askPurePTFilterState: AskPurePTFilterState?
  var pendingAskPurePTNavigation: PendingAskPurePTNavigation?
  @ObservationIgnored var isApplyingAskPurePTFilter = false
  @ObservationIgnored private var askPurePTStorage: AskPurePTStore?
  var askPurePT: AskPurePTStore {
    if let existing = askPurePTStorage {
      return existing
    }
    let created = AskPurePTStore(
      userDefaults: userDefaults,
      profileStore: profileStore,
      authorizedProfilesProvider: { [weak self] in
        self?.profiles ?? []
      },
      activeProfileIDProvider: { [weak self] in
        self?.selectedProfileID ?? UUID()
      },
      nowProvider: nowProvider
    )
    askPurePTStorage = created
    return created
  }

  /// Replaces the Ask PurePT store with a configured instance for isolated tests.
  func configureAskPurePTForTesting(_ store: AskPurePTStore) {
    askPurePTStorage = store
    store.syncLiveAuthorization()
  }
  var removalSafetyRevision: UInt64 {
    get { removalReclaimer.removalSafetyRevision }
    set { removalReclaimer.removalSafetyRevision = newValue }
  }
  var payloadGroupingRevision: UInt64 {
    get { removalReclaimer.payloadGroupingRevision }
    set { removalReclaimer.payloadGroupingRevision = newValue }
  }
  var reclaimInputsRevision: UInt64 {
    get { removalReclaimer.reclaimInputsRevision }
    set { removalReclaimer.reclaimInputsRevision = newValue }
  }
  var cachedRemovalSafetyFingerprint:
    (revision: UInt64, fingerprint: RemovalSafetyKey.PayloadFingerprint)?
  {
    get { removalReclaimer.cachedRemovalSafetyFingerprint }
    set { removalReclaimer.cachedRemovalSafetyFingerprint = newValue }
  }
  var removalSafetyFingerprintRecomputeCountForTesting: Int {
    get { removalReclaimer.removalSafetyFingerprintRecomputeCountForTesting }
    set { removalReclaimer.removalSafetyFingerprintRecomputeCountForTesting = newValue }
  }
  var activePayloadGrouping: PayloadGroupingTask? {
    get { removalReclaimer.activePayloadGrouping }
    set { removalReclaimer.activePayloadGrouping = newValue }
  }
  var cachedPayloadGroups: CachedPayloadGroups? {
    get { removalReclaimer.cachedPayloadGroups }
    set { removalReclaimer.cachedPayloadGroups = newValue }
  }
  var cachedReclaimReport: CachedReclaimReport? {
    get { removalReclaimer.cachedReclaimReport }
    set { removalReclaimer.cachedReclaimReport = newValue }
  }
  var cachedReclaimReportRevision: UInt64 {
    removalReclaimer.cachedReclaimReportRevision
  }
  var activeReclaimBuild: ActiveReclaimReportBuild? {
    get { removalReclaimer.activeReclaimBuild }
    set { removalReclaimer.activeReclaimBuild = newValue }
  }
  var nextReclaimBuildToken: UInt64 {
    get { removalReclaimer.nextReclaimBuildToken }
    set { removalReclaimer.nextReclaimBuildToken = newValue }
  }
  var payloadGroupingHookForTesting: (@Sendable () async -> Void)? {
    get { removalReclaimer.payloadGroupingHookForTesting }
    set { removalReclaimer.payloadGroupingHookForTesting = newValue }
  }
  var reclaimReportRecomputeCountForTesting: Int {
    get { removalReclaimer.reclaimReportRecomputeCountForTesting }
    set { removalReclaimer.reclaimReportRecomputeCountForTesting = newValue }
  }
  var payloadGroupsRebuildCountForTesting: Int {
    get { removalReclaimer.payloadGroupsRebuildCountForTesting }
    set { removalReclaimer.payloadGroupsRebuildCountForTesting = newValue }
  }
  var reclaimReportStaleRejectCountForTesting: Int {
    get { removalReclaimer.reclaimReportStaleRejectCountForTesting }
    set { removalReclaimer.reclaimReportStaleRejectCountForTesting = newValue }
  }
  var reclaimReportCoalesceCountForTesting: Int {
    get { removalReclaimer.reclaimReportCoalesceCountForTesting }
    set { removalReclaimer.reclaimReportCoalesceCountForTesting = newValue }
  }
  var reclaimReportCancelCountForTesting: Int {
    get { removalReclaimer.reclaimReportCancelCountForTesting }
    set { removalReclaimer.reclaimReportCancelCountForTesting = newValue }
  }
  var reclaimReportBuildHookForTesting:
    (
      @Sendable (
        ReclaimReportRequestKey, [Torrent], HitAndRunPolicy, [TorrentID: HitAndRunEvaluation],
        [TorrentID: TorrentID]?
      ) async -> ReclaimReport
    )?
  {
    get { removalReclaimer.reclaimReportBuildHookForTesting }
    set { removalReclaimer.reclaimReportBuildHookForTesting = newValue }
  }

  func liveTorrents(for request: PendingRemovalRequest) -> [Torrent] {
    request.torrentIDs.compactMap { torrentsByID[$0] }
  }

  /// A refresh must never silently narrow an outstanding removal request.
  func hasAllRemovalTargets(for request: PendingRemovalRequest) -> Bool {
    request.torrentIDs.allSatisfy { torrentsByID[$0] != nil }
  }

  func resolvePauseConfirmation(_ pending: PendingPauseConfirmation) -> ResolvedPauseConfirmation {
    let runningTargets: [Torrent]
    switch pending {
    case .single(let torrentID):
      if let torrent = torrentsByID[torrentID], !torrent.status.isPaused {
        runningTargets = [torrent]
      } else {
        runningTargets = []
      }
    case .batch(let torrentIDs):
      runningTargets = torrentIDs.compactMap { id in
        guard let torrent = torrentsByID[id], !torrent.status.isPaused else { return nil }
        return torrent
      }
    case .all:
      runningTargets = torrents.filter { !$0.status.isPaused }
    }

    var protectedTargets: [Torrent] = []
    var nonProtectedTargets: [Torrent] = []
    for torrent in runningTargets {
      if hitAndRunEvaluation(for: torrent).isProtected {
        protectedTargets.append(torrent)
      } else {
        nonProtectedTargets.append(torrent)
      }
    }
    return ResolvedPauseConfirmation(
      runningTargets: runningTargets,
      protectedTargets: protectedTargets,
      nonProtectedTargets: nonProtectedTargets
    )
  }

  var isLabelEditorPresented: Bool = false
  var labelEditorTargetIDs: Set<TorrentID> = []
  var isMoveDataSheetPresented: Bool = false
  var moveDataTargetIDs: Set<TorrentID> = []
  var isCreateTorrentSheetPresented: Bool = false

  // RSS watcher forwards
  var isRSSManagerPresented: Bool {
    get { rssWatcher.isRSSManagerPresented }
    set { rssWatcher.isRSSManagerPresented = newValue }
  }
  var rssFeeds: [RSSFeed] {
    get { rssWatcher.rssFeeds }
    set { rssWatcher.rssFeeds = newValue }
  }
  var hasCompletedInitialRSSLoad: Bool {
    get { rssWatcher.hasCompletedInitialRSSLoad }
    set { rssWatcher.hasCompletedInitialRSSLoad = newValue }
  }
  var hasPendingRSSSave: Bool {
    get { rssWatcher.hasPendingRSSSave }
    set { rssWatcher.hasPendingRSSSave = newValue }
  }
  var lastRSSPersistErrorMessage: String? {
    get { rssWatcher.lastRSSPersistErrorMessage }
    set { rssWatcher.lastRSSPersistErrorMessage = newValue }
  }
  var rssPreviewItemsByFeedID: [UUID: [RSSFeedItem]] {
    get { rssWatcher.rssPreviewItemsByFeedID }
    set { rssWatcher.rssPreviewItemsByFeedID = newValue }
  }
  var inFlightRSSFeedIDs: Set<UUID> {
    get { rssWatcher.inFlightRSSFeedIDs }
    set { rssWatcher.inFlightRSSFeedIDs = newValue }
  }
  var isPollingAllRSSFeeds: Bool {
    get { rssWatcher.isPollingAllRSSFeeds }
    set { rssWatcher.isPollingAllRSSFeeds = newValue }
  }
  var pendingRSSURLChanges: [UUID: RSSFeedStore.URLChange] {
    get { rssWatcher.pendingRSSURLChanges }
    set { rssWatcher.pendingRSSURLChanges = newValue }
  }
  var rssPollingTask: Task<Void, Never>? {
    get { rssWatcher.rssPollingTask }
    set { rssWatcher.rssPollingTask = newValue }
  }
  var rssFeedStore: RSSFeedStore { rssWatcher.rssFeedStore }
  var rssFeedFetcher: RSSFeedFetcher { rssWatcher.rssFeedFetcher }
  var rssLoadTask: Task<Void, Never>? {
    get { rssWatcher.rssLoadTask }
    set { rssWatcher.rssLoadTask = newValue }
  }
  var initialRSSLoad: RSSFeedStore.PendingLoad? {
    get { rssWatcher.initialRSSLoad }
    set { rssWatcher.initialRSSLoad = newValue }
  }
  var deletedBeforeInitialRSSLoad: Set<UUID> {
    get { rssWatcher.deletedBeforeInitialRSSLoad }
    set { rssWatcher.deletedBeforeInitialRSSLoad = newValue }
  }
  var rssFeedURLRevisions: [UUID: UUID] {
    get { rssWatcher.rssFeedURLRevisions }
    set { rssWatcher.rssFeedURLRevisions = newValue }
  }
  var rssPersistGeneration: UInt64 {
    get { rssWatcher.rssPersistGeneration }
    set { rssWatcher.rssPersistGeneration = newValue }
  }
  var pendingRSSWriteGeneration: UInt64? {
    get { rssWatcher.pendingRSSWriteGeneration }
    set { rssWatcher.pendingRSSWriteGeneration = newValue }
  }

  var trackerEditorRequest: TrackerEditorRequest?
  var isBatchTrackerReplaceSheetPresented: Bool = false
  var batchTrackerReplaceTargetIDs: Set<TorrentID> = []
  var isKeyboardShortcutsPresented: Bool = false
  var isMainWindowOpen: Bool = true
  var pendingMainWindowSheet: PendingMainWindowSheet?
  var hasPendingMainWindowSheet: Bool {
    pendingMainWindowSheet != nil || !queuedAddTorrentRequests.isEmpty
  }
  var queuedAddTorrentCount: Int { queuedAddTorrentRequests.count }

  // Update & diagnostics forwards
  var isUpdateSheetPresented: Bool {
    get { updateDiagnostics.isUpdateSheetPresented }
    set { updateDiagnostics.isUpdateSheetPresented = newValue }
  }
  var feedbackSheetKind: FeedbackReportKind? {
    get { updateDiagnostics.feedbackSheetKind }
    set { updateDiagnostics.feedbackSheetKind = newValue }
  }
  var lastRPCErrorCategory: DiagnosticErrorCategory {
    get { updateDiagnostics.lastRPCErrorCategory }
    set { updateDiagnostics.lastRPCErrorCategory = newValue }
  }
  var updateCheckState: UpdateCheckState {
    get { updateDiagnostics.updateCheckState }
    set { updateDiagnostics.updateCheckState = newValue }
  }
  var autoCheckForUpdates: Bool {
    get { updateDiagnostics.autoCheckForUpdates }
    set {
      updateDiagnostics.autoCheckForUpdates = newValue
      userDefaults.set(newValue, forKey: Keys.autoCheckForUpdates)
      syncInAppUpdaterPreferences()
      reconcileBackgroundUpdateScheduler()
    }
  }
  var updateCheckFrequency: UpdateCheckFrequency {
    get { updateDiagnostics.updateCheckFrequency }
    set {
      updateDiagnostics.updateCheckFrequency = newValue
      userDefaults.set(newValue.rawValue, forKey: Keys.updateCheckFrequency)
      syncInAppUpdaterPreferences()
      reconcileBackgroundUpdateScheduler()
    }
  }
  var lastUpdateCheckAt: Date? {
    get { updateDiagnostics.lastUpdateCheckAt }
    set {
      updateDiagnostics.lastUpdateCheckAt = newValue
      if let newValue {
        userDefaults.set(newValue.timeIntervalSince1970, forKey: Keys.lastUpdateCheckAt)
      } else {
        userDefaults.removeObject(forKey: Keys.lastUpdateCheckAt)
      }
    }
  }
  var skippedUpdateVersion: String? {
    get { updateDiagnostics.skippedUpdateVersion }
    set {
      let normalized = UpdateSchedulePolicy.normalizedVersionKey(newValue)
      updateDiagnostics.skippedUpdateVersion = normalized
      if let normalized {
        userDefaults.set(normalized, forKey: Keys.skippedUpdateVersion)
      } else {
        userDefaults.removeObject(forKey: Keys.skippedUpdateVersion)
      }
    }
  }
  var remindLaterUntil: Date? {
    get { updateDiagnostics.remindLaterUntil }
    set {
      updateDiagnostics.remindLaterUntil = newValue
      if let newValue {
        userDefaults.set(newValue.timeIntervalSince1970, forKey: Keys.remindLaterUntil)
      } else {
        userDefaults.removeObject(forKey: Keys.remindLaterUntil)
      }
    }
  }
  var isBackgroundCheckingForUpdates: Bool {
    get { updateDiagnostics.isBackgroundCheckingForUpdates }
    set { updateDiagnostics.isBackgroundCheckingForUpdates = newValue }
  }
  var isUsingInAppUpdater: Bool {
    get { updateDiagnostics.isUsingInAppUpdater }
    set { updateDiagnostics.isUsingInAppUpdater = newValue }
  }
  var canCheckForInAppUpdates: Bool {
    get { updateDiagnostics.canCheckForInAppUpdates }
    set { updateDiagnostics.canCheckForInAppUpdates = newValue }
  }
  var canCheckForUpdates: Bool { updateDiagnostics.canCheckForUpdates }
  var backgroundUpdateCheckTask: Task<Void, Never>? {
    get { updateDiagnostics.backgroundUpdateCheckTask }
    set { updateDiagnostics.backgroundUpdateCheckTask = newValue }
  }
  var hasAttemptedLaunchUpdateCheck: Bool {
    get { updateDiagnostics.hasAttemptedLaunchUpdateCheck }
    set { updateDiagnostics.hasAttemptedLaunchUpdateCheck = newValue }
  }
  var activeUpdateCheckIsManual: Bool {
    get { updateDiagnostics.activeUpdateCheckIsManual }
    set { updateDiagnostics.activeUpdateCheckIsManual = newValue }
  }
  var isUpdateCheckInFlight: Bool {
    get { updateDiagnostics.isUpdateCheckInFlight }
    set { updateDiagnostics.isUpdateCheckInFlight = newValue }
  }
  var updateCheckWaiters: [CheckedContinuation<Void, Never>] {
    get { updateDiagnostics.updateCheckWaiters }
    set { updateDiagnostics.updateCheckWaiters = newValue }
  }
  var updateCheckWaiterCountForTesting: Int {
    updateDiagnostics.updateCheckWaiters.count
  }

  let currentAppVersion: String
  let currentAppBuildNumber: String
  var isUpdatingGlobalBandwidth: Bool = false
  var isUpdatingDaemonSettings: Bool = false
  var selectedSettingsTab: SettingsTab = .servers
  var actionNotice: ActionNotice?
  var isAppActive: Bool = true
  var isMenuBarPopoverVisible: Bool = false
  var isWindowOccluded: Bool = false

  // MARK: - Infrastructure

  static let fullResyncIntervalTicks: Int = 20
  static let maxDeltaSyncAge: TimeInterval = 45.0
  static let transferHistoryRecordInterval: TimeInterval = 60
  static let transferHistoryByteDeltaThreshold: Int64 = 10 * 1_048_576
  static let transferHistoryMinByteDeltaInterval: TimeInterval = 30
  static let quotaAlertMinRecomputeInterval: TimeInterval = 30

  var client: any TorrentBackend
  let userDefaults: UserDefaults
  let credentialStore: any CredentialStoring
  let profileStore: PurePTStore
  let pushSecretStore: any PushSecretStoring
  let pushDispatcher: PushNotificationDispatcher
  let launchAtLoginService: any LaunchAtLoginManaging
  let rpcTransport: (any RPCTransport)?
  let notificationDeliverer: any UserNotificationDelivering
  let dockTileUpdater: any DockTileUpdating
  let appearanceApplier: any AppAppearanceApplying
  let languageApplier: any AppLanguageApplying
  let updateChecker: any UpdateChecking
  @ObservationIgnored var inAppUpdater: (any InAppUpdating)?
  let clipboardWriter: any ClipboardWriting
  let externalURLOpener: any ExternalURLOpening
  let localFileOpener: any LocalFileOpening
  let diagnosticsEnvironmentProvider: @Sendable () -> DiagnosticsEnvironment
  let trashFileHandler: @Sendable (URL) throws -> Void
  let nowProvider: @Sendable () -> Date
  let backupStorage: SettingsBackupStorage
  let taskArchiveStorage: TaskMetadataArchiveStorage
  var lastBackupMetadata: BackupMetadataRecord?
  var lastTaskArchiveIndex: TaskMetadataArchiveStorage.IndexRecord?
  var restoreSafetyHold: RestoreSafetyHoldState = .inactive
  let backgroundAutomationEnabled: Bool
  var isInteractiveSessionActive: Bool
  @ObservationIgnored var hasStartedInteractiveServices: Bool = false
  @ObservationIgnored var pollingTask: Task<Void, Never>?
  @ObservationIgnored var profileSwitchTask: Task<Void, Never>?
  @ObservationIgnored var profileMetadataSyncTask: Task<Void, Never>?
  @ObservationIgnored var isLabelMutationInFlight: Bool = false
  @ObservationIgnored var labelMutationWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored var isPollingDesired: Bool = false
  internal var activeClientForTesting: any TorrentBackend { client }
  @ObservationIgnored var lastRefreshStartedEpoch: Int = -1
  @ObservationIgnored var refreshGeneration: UInt64 = 0
  @ObservationIgnored var pendingForceFullSync: Bool = false
  @ObservationIgnored var pendingForceSessionFetch: Bool = false
  @ObservationIgnored var beforeRefreshSessionStateForTesting: (@MainActor () async -> Void)?
  @ObservationIgnored
  var endpointSafetyRetrySleepHandlerForTesting: (@Sendable (TimeInterval) async throws -> Void)?
  @ObservationIgnored var activeQBitSyncCount: Int = 0
  @ObservationIgnored var lastSuccessfulSyncAt: Date?
  @ObservationIgnored var lastSyncedSessionState: BackendSessionSyncState?
  @ObservationIgnored var portTestTask: Task<Void, Never>?
  @ObservationIgnored var inspectorDetailsTask: Task<Void, Never>?
  @ObservationIgnored var noticeDismissTask: Task<Void, Never>?
  var connectionEpoch: Int { rpcExecutor.connectionEpoch }
  @ObservationIgnored var sessionConfigGeneration: Int = 0
  @ObservationIgnored var inspectorDetailsGeneration: Int = 0
  @ObservationIgnored var selectedTorrentFilesLastRefreshedAt: Date?
  @ObservationIgnored var pollTickCount: Int = 0
  @ObservationIgnored var hasCompletedFullTorrentSync: Bool = false
  @ObservationIgnored var deltaTicksSinceFullSync: Int = 0
  @ObservationIgnored var pollingBackoff = PollingBackoffPolicy()
  @ObservationIgnored var pendingCredentialMigrationIDs: Set<UUID> = []
  @ObservationIgnored var pendingCredentialSaveIDs: Set<UUID> = []
  @ObservationIgnored var pendingServerPasswordReplacementIDs: Set<UUID> = []
  var serverCredentialFailures: [UUID: KeychainAccessFailure] = [:]
  var failedCredentialLoadIDs: Set<UUID> {
    Set(serverCredentialFailures.keys)
  }
  @ObservationIgnored var suppressPendingCredentialRetryInPersist: Bool = false
  @ObservationIgnored var portTestGeneration: Int = 0
  @ObservationIgnored var lastTestedPeerPort: Int?
  @ObservationIgnored var nonTestingPortReachability: PortReachability = .unknown
  @ObservationIgnored var torrentsByID: [TorrentID: Torrent] = [:]
  @ObservationIgnored var torrentDeltaIdentityIndex: TorrentDeltaIdentityIndex?
  @ObservationIgnored
  var torrentSearchIndex = TorrentSearchIndex(localeIdentifier: L10n.currentLocale)
  @ObservationIgnored var hitAndRunEvaluationsByID: [TorrentID: HitAndRunEvaluation] = [:]
  @ObservationIgnored var cachedProtectedTorrentCount: Int = 0
  var filterCounts = SidebarFilterCounts()
  var trackerGroups: [TrackerGroup] = []
  var labelGroups: [LabelGroup] = []
  var knownLabels: [String] = []
  var serverCategories: [TorrentCategory] = [] {
    didSet {
      if serverCategories != oldValue {
        cachedCategoryGroupsState = nil
      }
    }
  }
  var categoryGroups: [CategoryGroup] = []
  var isSidebarCategoriesExpanded: Bool = true
  var isCategoryManagerPresented: Bool = false
  var categoryManagerEditingName: String?
  var categoryErrorMessage: String?
  var discoveredDownloadDirs: [DiscoveredDownloadDirectory] = []
  var hasAnyTorrents: Bool = false
  var hasSelectedTorrents: Bool = false
  var hasFilteredTorrents: Bool = false
  var allSelectedTorrentsPaused: Bool = false
  var hitAndRunWarningRevision: UInt64 = 0
  @ObservationIgnored var untrackedTorrents: [Torrent] = []
  @ObservationIgnored var cachedDerivedSummary: DerivedTorrentSummary?
  @ObservationIgnored var cachedCategoryGroupsState: CategoryGroupsCacheState?
  @ObservationIgnored var cachedDirectorySuggestions:
    (inputs: DirectorySuggestionInputs, values: [DownloadDirectorySuggestion])?
  @ObservationIgnored var cachedSeedingAggregation: CachedSeedingAggregation?
  @ObservationIgnored var cachedSeedingAnalytics: CachedSeedingAnalytics?
  @ObservationIgnored var cachedFilteredTorrents: [Torrent]?
  @ObservationIgnored var cachedFilteredTorrentIDSet: Set<TorrentID>?
  @ObservationIgnored var filteredTorrentsSparseReorderCountForTesting: Int = 0
  @ObservationIgnored var cachedSelectedTorrents: [Torrent]?
  @ObservationIgnored var suppressTorrentsDidSetRebuild: Bool = false
  @ObservationIgnored var activeManualRefreshCount: Int = 0
  @ObservationIgnored var lastPollCompletedAt: Date?
  @ObservationIgnored var inFlightActionKeys: Set<InFlightActionKey> = []
  @ObservationIgnored
  var activeOptimisticTorrentOverlays: [TorrentID: OptimisticTorrentOverlay] = [:]
  @ObservationIgnored var activeOptimisticFileWanted: [TorrentID: [Int: Bool]] = [:]
  @ObservationIgnored var activeOptimisticFilePriority: [TorrentID: [Int: Int]] = [:]
  @ObservationIgnored internal var derivedSummaryRecomputeCountForTesting: Int = 0
  @ObservationIgnored internal var categoryGroupsRecomputeCountForTesting: Int = 0
  @ObservationIgnored var directorySummaryRecomputeCountForTesting = 0
  @ObservationIgnored var directorySuggestionsRecomputeCountForTesting = 0
  @ObservationIgnored internal var filteredTorrentsRecomputeCountForTesting: Int = 0
  @ObservationIgnored internal var seedingAnalyticsRecomputeCountForTesting: Int = 0
  @ObservationIgnored internal var seedingAnalyticsSnapshotCountForTesting: Int = 0
  @ObservationIgnored internal var seedingAnalyticsIncrementalUpdateCountForTesting: Int = 0
  internal var deltaTicksSinceFullSyncForTesting: Int { deltaTicksSinceFullSync }
  internal var pollTickCountForTesting: Int { pollTickCount }
  internal var pendingForceFullSyncForTesting: Bool { pendingForceFullSync }
  internal var pendingForceSessionFetchForTesting: Bool { pendingForceSessionFetch }
  internal var searchIndexEntryCountForTesting: Int {
    torrentSearchIndex.count
  }
  internal var searchIndexFullRebuildCountForTesting: Int {
    torrentSearchIndex.fullRebuildCountForTesting
  }
  internal var searchIndexIncrementalUpdateCountForTesting: Int {
    torrentSearchIndex.incrementalUpdateCountForTesting
  }
  @ObservationIgnored let lifecycleObserverBag = NotificationObserverBag()
  @ObservationIgnored let workspaceObserverBag = NotificationObserverBag(
    center: NSWorkspace.shared.notificationCenter
  )
  internal var activeLifecycleObserverCountForTesting: Int { lifecycleObserverBag.count }
  @ObservationIgnored let transferHistoryStore: any TransferHistoryStoring
  @ObservationIgnored let batchOperationLogStore: any BatchOperationLogStoring
  @ObservationIgnored let fleetReannounceRateLimiter: ReannounceRateLimiter
  var batchOperationRecords: [BatchOperationRecord] = []
  var batchHistoryRetention: BatchHistoryRetentionPolicy = .default
  var isBatchHistorySheetPresented: Bool = false
  var pendingLabelUndoPreview: BatchLabelUndoPreview?
  var batchHistoryLastError: String?
  var reconcilingBatchRecordIDs: Set<UUID> = []
  var isReconcilingAllBatchRecords: Bool = false
  var batchHistoryReconciliationNotice: ActionNotice?
  let widgetSnapshotStore: WidgetSnapshotStore?
  let widgetCenterReloader: any WidgetCenterReloading
  @ObservationIgnored var widgetSnapshotWriteTask: Task<Void, Never>?
  @ObservationIgnored var priorWidgetSnapshotWriteTask: Task<Void, Never>?
  @ObservationIgnored var widgetSnapshotWriteTaskToken: UUID?
  @ObservationIgnored var widgetSnapshotSaveOverrideForTesting:
    (@Sendable (WidgetStatusSnapshot) async throws -> Void)?
  @ObservationIgnored var pendingWidgetSnapshotJob: PendingWidgetSnapshotJob?
  @ObservationIgnored var hasPendingWidgetSnapshotWrite: Bool = false
  @ObservationIgnored var widgetSnapshotSaveInFlight: Bool = false
  @ObservationIgnored var lastWidgetSnapshotSavedAt: Date?
  @ObservationIgnored var hasPendingWidgetCenterReload: Bool = false
  @ObservationIgnored var widgetCenterReloadInFlight: Bool = false
  @ObservationIgnored var pendingWidgetReloadOnly: Bool = false
  @ObservationIgnored var lastWidgetSnapshotPublishedAt: Date?
  @ObservationIgnored var lastWidgetSnapshotFailureAt: Date?
  @ObservationIgnored var lastFailedWidgetSnapshotSignature: WidgetSnapshotSignature?
  @ObservationIgnored var lastWidgetCenterReloadAt: Date?
  @ObservationIgnored var lastWidgetSnapshotSignature: WidgetSnapshotSignature?
  @ObservationIgnored var transferHistoryLoadTask: Task<Void, Never>?
  @ObservationIgnored var lastTransferHistoryRecordedAt: Date?
  @ObservationIgnored var lastTransferHistoryHourStart: Date?
  @ObservationIgnored var lastTransferHistoryTotalUploaded: Int64?
  @ObservationIgnored var lastTransferHistoryTotalDownloaded: Int64?
  @ObservationIgnored var mainWindowOpener: (@MainActor () -> Void)?

  enum Keys {
    static let profiles = AppPersistenceKeys.profiles
    static let selectedProfileID = AppPersistenceKeys.selectedProfileID
    static let pollingInterval = "PurePT.pollingInterval"
    static let fleetPollingInterval = "PurePT.fleetPollingInterval"
    static let pausePollingInBackground = "PurePT.pausePollingInBackground"
    static let ptSafeModeEnabled = AppPersistenceKeys.ptSafeModeEnabled
    static let confirmBeforeDelete = "PurePT.confirmBeforeDelete"
    static let hitAndRunPolicy = AppPersistenceKeys.hitAndRunPolicy
    static let trackerProfiles = AppPersistenceKeys.trackerProfiles
    static let reclaimCriteria = "PurePT.reclaimCriteria"
    static let watchFolderSettings = "PurePT.watchFolderSettings"
    static let rssFeeds = "PurePT.rssFeeds"
    static let notificationSettings = "PurePT.notificationSettings"
    static let pushNotificationSettings = "PurePT.pushNotificationSettings"
    static let trackerQuotaAlertPolicy = "PurePT.trackerQuotaAlertPolicy"
    static let menuBarDisplayMode = "PurePT.menuBarDisplayMode"
    static let appearanceMode = AppAppearanceMode.userDefaultsKey
    static let languageMode = AppLanguageMode.userDefaultsKey
    static let isSidebarSparklineExpanded = "PurePT.isSidebarSparklineExpanded"
    static let isInspectorPresented = "PurePT.isInspectorPresented"
    static let selectedInspectorTab = "PurePT.selectedInspectorTab"
    static let isSidebarTrackersExpanded = "PurePT.isSidebarTrackersExpanded"
    static let isSidebarLabelsExpanded = "PurePT.isSidebarLabelsExpanded"
    static let torrentViewMode = "PurePT.torrentViewMode"
    static let cardDensity = "PurePT.cardDensity"
    static let dockBadgeMode = "PurePT.dockBadgeMode"
    static let tableColumnCustomization = "PurePT.tableColumnCustomization"
    static let hasCompletedOnboarding = AppPersistenceKeys.hasCompletedOnboarding
    static let restoreSafetyHold = AppPersistenceKeys.restoreSafetyHold
    static let autoCheckForUpdates = AppPersistenceKeys.autoCheckForUpdates
    static let updateCheckFrequency = AppPersistenceKeys.updateCheckFrequency
    static let lastUpdateCheckAt = "PurePT.lastUpdateCheckAt"
    static let skippedUpdateVersion = "PurePT.skippedUpdateVersion"
    static let remindLaterUntil = "PurePT.remindLaterUntil"
  }

  init(
    profiles: [ServerProfile]? = nil,
    selectedProfileID: UUID? = nil,
    transport: (any RPCTransport)? = nil,
    userDefaults: UserDefaults = .standard,
    autoStartPolling: Bool = true,
    deferInteractiveStartup: Bool = false,
    notificationDeliverer: (any UserNotificationDelivering)? = nil,
    dockTileUpdater: (any DockTileUpdating)? = nil,
    credentialStore: (any CredentialStoring)? = nil,
    rssCredentialStore: (any CredentialStoring)? = nil,
    rssHTTPTransport: (any RSSHTTPTransport)? = nil,
    rssFileURL: URL? = nil,
    rssInitialLoadGate: (@Sendable () async -> Void)? = nil,
    pushSecretStore: (any PushSecretStoring)? = nil,
    pushTransport: (any PushHTTPTransport)? = nil,
    launchAtLoginService: (any LaunchAtLoginManaging)? = nil,
    appearanceApplier: (any AppAppearanceApplying)? = nil,
    languageApplier: (any AppLanguageApplying)? = nil,
    watchFolderMonitor: WatchFolderMonitor = WatchFolderMonitor(),
    updateChecker: any UpdateChecking = GitHubUpdateChecker(),
    inAppUpdater: (any InAppUpdating)? = nil,
    clipboardWriter: (any ClipboardWriting)? = nil,
    externalURLOpener: (any ExternalURLOpening)? = nil,
    localFileOpener: (any LocalFileOpening)? = nil,
    diagnosticsEnvironmentProvider: @escaping @Sendable () -> DiagnosticsEnvironment =
      DiagnosticsEnvironment.current,
    currentAppVersion: String = AppVersionProvider.shortVersion(),
    currentAppBuildNumber: String = AppVersionProvider.buildNumber(),
    trashFileHandler: @escaping @Sendable (URL) throws -> Void = { url in
      try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    },
    nowProvider: @escaping @Sendable () -> Date = Date.init,
    mainWindowOpener: (@MainActor () -> Void)? = nil,
    transferHistoryStore: (any TransferHistoryStoring)? = nil,
    batchOperationLogStore: (any BatchOperationLogStoring)? = nil,
    fleetReannounceRateLimiter: ReannounceRateLimiter? = nil,
    widgetSnapshotStore: WidgetSnapshotStore? = nil,
    widgetCenterReloader: (any WidgetCenterReloading)? = nil,
    backupStorage: SettingsBackupStorage? = nil,
    taskArchiveStorage: TaskMetadataArchiveStorage? = nil,
    fleetMonitor: FleetMonitor? = nil
  ) {
    self.mainWindowOpener = mainWindowOpener
    self.widgetSnapshotStore =
      widgetSnapshotStore ?? (autoStartPolling ? WidgetSnapshotStore() : nil)
    self.widgetCenterReloader =
      widgetCenterReloader
      ?? (autoStartPolling ? LiveWidgetCenterReloader() : NoopWidgetCenterReloader())
    self.userDefaults = userDefaults
    self.rpcTransport = transport
    let resolvedFleetMonitor = fleetMonitor ?? FleetMonitor(transport: transport)
    self.transferHistoryStore =
      transferHistoryStore
      ?? (autoStartPolling
        ? FileTransferHistoryStore(loadSynchronously: false)
        : InMemoryTransferHistoryStore())
    let usesLiveBatchLogStorage = autoStartPolling && userDefaults === UserDefaults.standard
    self.batchOperationLogStore =
      batchOperationLogStore
      ?? (usesLiveBatchLogStorage
        ? FileBatchOperationLogStore()
        : InMemoryBatchOperationLogStore())
    self.fleetReannounceRateLimiter =
      fleetReannounceRateLimiter
      ?? ReannounceRateLimiter(
        userDefaultsBox: usesLiveBatchLogStorage ? UserDefaultsBox(userDefaults) : nil
      )
    self.notificationDeliverer =
      notificationDeliverer
      ?? (autoStartPolling ? SystemNotificationDeliverer() : NoopNotificationDeliverer())
    self.dockTileUpdater =
      dockTileUpdater ?? (autoStartPolling ? SystemDockTileController() : NoopDockTileUpdater())
    let resolvedCredentialStore =
      credentialStore ?? (autoStartPolling ? KeychainCredentialStore() : InMemoryCredentialStore())
    self.credentialStore = resolvedCredentialStore
    self.profileStore = PurePTStore(
      userDefaults: userDefaults,
      credentialStore: resolvedCredentialStore
    )
    let resolvedRSSCredentialStore =
      rssCredentialStore
      ?? (autoStartPolling
        ? KeychainCredentialStore(
          service: KeychainCredentialStore.rssFeedURLService,
          itemLabel: "PurePT RSS Feed URL"
        )
        : InMemoryCredentialStore())
    let usesLiveStorage = autoStartPolling && userDefaults === UserDefaults.standard
    let resolvedRSSStore = RSSFeedStore(
      userDefaults: userDefaults,
      userDefaultsKey: Keys.rssFeeds,
      credentialStore: resolvedRSSCredentialStore,
      fileURL: rssFileURL ?? (usesLiveStorage ? RSSFeedStore.defaultFileURL() : nil)
    )
    let resolvedBackupStorage =
      backupStorage
      ?? (usesLiveStorage
        ? SettingsBackupStorage()
        : SettingsBackupStorage(
          directoryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("purept-backups-isolated-\(UUID().uuidString)")
        ))
    self.backupStorage = resolvedBackupStorage
    let resolvedTaskArchiveStorage =
      taskArchiveStorage
      ?? (usesLiveStorage
        ? TaskMetadataArchiveStorage()
        : TaskMetadataArchiveStorage(
          directoryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("purept-task-backups-isolated-\(UUID().uuidString)")
        ))
    self.taskArchiveStorage = resolvedTaskArchiveStorage
    self.lastTaskArchiveIndex = resolvedTaskArchiveStorage.loadIndex()
    var didRecoverInterruptedRestore = false
    var restoreRecoveryFailureDetail: String?
    do {
      didRecoverInterruptedRestore = try SettingsRestoreCommitter()
        .recoverInterruptedRestoreIfNeeded(
          rssFeedStore: resolvedRSSStore,
          userDefaults: userDefaults,
          rollbackDirectoryURL: resolvedBackupStorage.rollbackDirectoryURL
        )
    } catch {
      restoreRecoveryFailureDetail = SensitiveTextRedactor.redactSensitiveText(
        error.localizedDescription
      )
    }
    self.lastBackupMetadata = resolvedBackupStorage.loadMetadataIndex()
    if restoreRecoveryFailureDetail != nil {
      RestoreSafetyHoldState(
        holdWatchFolder: true, holdOutgoingNotifications: true,
        holdAllAfterCorruptState: true
      ).save(to: userDefaults)
    }
    self.restoreSafetyHold = RestoreSafetyHoldState.load(from: userDefaults)
    let resolvedRSSWatcher = RSSWatcherCoordinator(
      rssFeedStore: resolvedRSSStore,
      rssFeedFetcher: RSSFeedFetcher(
        transport: rssHTTPTransport ?? RSSFeedFetcher.makeDefaultTransport()
      )
    )
    let rssLoadResult: RSSFeedLoadResult?
    if resolvedRSSStore.isFileBacked {
      resolvedRSSWatcher.rssFeeds = []
      resolvedRSSWatcher.hasCompletedInitialRSSLoad = false
      rssLoadResult = nil
    } else {
      let loaded = resolvedRSSStore.loadFeedsResult()
      resolvedRSSWatcher.rssFeeds = loaded.feeds
      resolvedRSSWatcher.hasCompletedInitialRSSLoad = true
      rssLoadResult = loaded
    }
    self.rssWatcher = resolvedRSSWatcher

    let resolvedPushSecretStore =
      pushSecretStore
      ?? (autoStartPolling
        ? KeychainCredentialStore(
          service: KeychainCredentialStore.pushWebhookService,
          itemLabel: "PurePT Push Webhook Secret"
        )
        : (resolvedCredentialStore as? any PushSecretStoring) ?? InMemoryCredentialStore())
    self.pushSecretStore = resolvedPushSecretStore
    self.pushDispatcher = PushNotificationDispatcher(
      transport: pushTransport ?? LivePushHTTPTransport(),
      secretStore: resolvedPushSecretStore
    )
    let resolvedLaunchService =
      launchAtLoginService
      ?? (autoStartPolling ? SystemLaunchAtLoginService() : NoopLaunchAtLoginService())
    self.launchAtLoginService = resolvedLaunchService
    self.appearanceApplier =
      appearanceApplier
      ?? (autoStartPolling ? SystemAppearanceController() : NoopAppearanceApplier())
    self.languageApplier =
      languageApplier
      ?? (autoStartPolling ? SystemLanguageController() : NoopLanguageApplier())
    self.watchFolder = WatchFolderCoordinator(
      watchFolderSettings: Self.loadWatchFolderSettings(from: userDefaults),
      watchFolderMonitor: watchFolderMonitor
    )
    self.updateChecker = updateChecker
    self.inAppUpdater =
      inAppUpdater
      ?? (autoStartPolling ? SparkleUpdaterFactory.makeDefaultIfConfigured() : nil)
    self.clipboardWriter =
      clipboardWriter ?? (autoStartPolling ? SystemClipboardWriter() : NoopClipboardWriter())
    self.externalURLOpener =
      externalURLOpener
      ?? (autoStartPolling ? SystemExternalURLOpener() : NoopExternalURLOpener())
    self.localFileOpener =
      localFileOpener
      ?? (autoStartPolling ? SystemLocalFileOpener() : NoopLocalFileOpener())
    self.diagnosticsEnvironmentProvider = diagnosticsEnvironmentProvider
    self.currentAppVersion = currentAppVersion
    self.currentAppBuildNumber = currentAppBuildNumber
    self.trashFileHandler = trashFileHandler
    self.nowProvider = nowProvider
    self.backgroundAutomationEnabled = autoStartPolling
    self.isInteractiveSessionActive = !deferInteractiveStartup

    let initialAutoCheck = userDefaults.object(forKey: Keys.autoCheckForUpdates) as? Bool ?? true
    let initialFrequency: UpdateCheckFrequency
    if let rawFrequency = userDefaults.string(forKey: Keys.updateCheckFrequency),
      let frequency = UpdateCheckFrequency(rawValue: rawFrequency)
    {
      initialFrequency = frequency
    } else {
      initialFrequency = .daily
    }
    let initialLastCheck = (userDefaults.object(forKey: Keys.lastUpdateCheckAt) as? Double)
      .map(Date.init(timeIntervalSince1970:))
    let initialSkipped = UpdateSchedulePolicy.normalizedVersionKey(
      userDefaults.string(forKey: Keys.skippedUpdateVersion)
    )
    let initialRemindLater = (userDefaults.object(forKey: Keys.remindLaterUntil) as? Double)
      .map(Date.init(timeIntervalSince1970:))
    self.updateDiagnostics = UpdateDiagnosticsStore(
      autoCheckForUpdates: initialAutoCheck,
      updateCheckFrequency: initialFrequency,
      lastUpdateCheckAt: initialLastCheck,
      skippedUpdateVersion: initialSkipped,
      remindLaterUntil: initialRemindLater
    )

    let loadedProfiles: [ServerProfile]
    let pendingMigrations: Set<UUID>
    let failedLoadsByID: [UUID: KeychainAccessFailure]
    if let profiles, !profiles.isEmpty {
      loadedProfiles = profiles
      pendingMigrations = []
      failedLoadsByID = [:]
    } else {
      let result = Self.loadProfiles(
        from: userDefaults,
        credentialStore: resolvedCredentialStore
      )
      loadedProfiles = result.profiles
      pendingMigrations = result.pendingMigrationIDs
      var classified = result.failedLoadsByID
      for id in result.failedLoadIDs where classified[id] == nil {
        classified[id] = KeychainAccessFailure(
          kind: .other,
          status: nil,
          redactedMessage: L10n.string(
            "Saved password could not be read from local Keychain. Retry access or replace it."
          )
        )
      }
      failedLoadsByID = classified
    }
    self.pendingCredentialMigrationIDs = pendingMigrations
    self.serverCredentialFailures = failedLoadsByID
    self.profiles = loadedProfiles

    let shouldPresentOnboarding = Self.shouldPresentOnboardingOnLaunch(userDefaults: userDefaults)
    self.hasCompletedOnboarding = !shouldPresentOnboarding
    self.isOnboardingPresented = autoStartPolling && shouldPresentOnboarding
    self.launchAtLoginStatus = resolvedLaunchService.status

    let savedID =
      selectedProfileID
      ?? userDefaults.string(forKey: Keys.selectedProfileID).flatMap(UUID.init(uuidString:))
    let resolvedProfileID: UUID
    if let savedID, loadedProfiles.contains(where: { $0.id == savedID }) {
      resolvedProfileID = savedID
    } else {
      resolvedProfileID = loadedProfiles[0].id
    }
    self.selectedProfileID = resolvedProfileID

    let storedInterval = userDefaults.object(forKey: Keys.pollingInterval) as? Double
    self.pollingInterval = Self.sanitizePollingInterval(
      storedInterval ?? Self.defaultPollingInterval
    )

    let storedFleetInterval = userDefaults.object(forKey: Keys.fleetPollingInterval) as? Double
    self.fleetPollingInterval = FleetMonitor.sanitizePollingInterval(
      storedFleetInterval ?? FleetMonitor.defaultPollingInterval
    )

    self.pausePollingInBackground =
      userDefaults.object(forKey: Keys.pausePollingInBackground) as? Bool ?? false
    self.ptSafeModeEnabled =
      userDefaults.object(forKey: Keys.ptSafeModeEnabled) as? Bool ?? true
    self.confirmBeforeDelete =
      userDefaults.object(forKey: Keys.confirmBeforeDelete) as? Bool ?? true
    self.hitAndRunPolicy = Self.loadHitAndRunPolicy(from: userDefaults)
    do {
      self.trackerProfiles = try profileStore.loadTrackerProfilesStrict() ?? []
    } catch {
      self.trackerProfiles = []
      self.trackerProfilesUnreadable = true
      Self.logger.error("Could not load stored tracker profiles")
    }
    self.reclaimCriteria = Self.loadReclaimCriteria(from: userDefaults)
    self.notificationSettings = Self.loadNotificationSettings(from: userDefaults)
    self.pushNotificationSettings = Self.loadPushNotificationSettings(from: userDefaults)
    self.trackerQuotaAlertPolicy = Self.loadTrackerQuotaAlertPolicy(from: userDefaults)
    self.transferHistory = self.transferHistoryStore.history(for: resolvedProfileID)
    if let loadError = self.batchOperationLogStore.loadError {
      self.batchHistoryLastError = SensitiveTextRedactor.redactSensitiveText(loadError)
    } else {
      do {
        try self.batchOperationLogStore.markRestartPendingAsUnknown(now: nowProvider())
        try self.batchOperationLogStore.pruneExpired(now: nowProvider())
      } catch {
        self.batchHistoryLastError = SensitiveTextRedactor.redactSensitiveText(
          error.localizedDescription
        )
      }
    }
    self.batchHistoryRetention = self.batchOperationLogStore.loadRetentionPolicy()
    self.batchOperationRecords = self.batchOperationLogStore.loadAll()
    if let rawMode = userDefaults.string(forKey: Keys.menuBarDisplayMode),
      let mode = MenuBarDisplayMode(rawValue: rawMode)
    {
      self.menuBarDisplayMode = mode
    } else {
      self.menuBarDisplayMode = .compactStacked
    }
    self.appearanceMode = AppAppearanceMode.loadPersisted(from: userDefaults)
    self.languageMode = AppLanguageMode.loadPersisted(from: userDefaults)
    self.isSidebarSparklineExpanded =
      userDefaults.object(forKey: Keys.isSidebarSparklineExpanded) as? Bool ?? true
    self.isInspectorPresented =
      userDefaults.object(forKey: Keys.isInspectorPresented) as? Bool ?? false
    if let rawInspectorTab = userDefaults.string(forKey: Keys.selectedInspectorTab),
      let inspectorTab = InspectorTab(rawValue: rawInspectorTab)
    {
      self.selectedInspectorTab = inspectorTab
    } else {
      self.selectedInspectorTab = .overview
    }
    self.isSidebarTrackersExpanded =
      userDefaults.object(forKey: Keys.isSidebarTrackersExpanded) as? Bool ?? true
    self.isSidebarLabelsExpanded =
      userDefaults.object(forKey: Keys.isSidebarLabelsExpanded) as? Bool ?? true
    if let rawViewMode = userDefaults.string(forKey: Keys.torrentViewMode),
      let viewMode = TorrentViewMode(rawValue: rawViewMode)
    {
      self.torrentViewMode = viewMode
    } else {
      self.torrentViewMode = .cards
    }
    if let rawDensity = userDefaults.string(forKey: Keys.cardDensity),
      let density = CardDensity(rawValue: rawDensity)
    {
      self.cardDensity = density
    } else {
      self.cardDensity = .comfortable
    }
    if let rawDockMode = userDefaults.string(forKey: Keys.dockBadgeMode),
      let dockMode = DockBadgeMode(rawValue: rawDockMode)
    {
      self.dockBadgeMode = dockMode
    } else {
      self.dockBadgeMode = .countAndProgress
    }
    self.tableColumnCustomization = Self.loadTableColumnCustomization(from: userDefaults)

    let activeProfile =
      loadedProfiles.first(where: { $0.id == resolvedProfileID }) ?? loadedProfiles[0]
    self.profilesByID = Dictionary(
      loadedProfiles.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    self.fleetBridge = FleetBridgeStore(
      fleetMonitor: resolvedFleetMonitor,
      activeServerTelemetry: FleetServerTelemetry.connecting(
        for: activeProfile,
        isSelected: true
      ),
      fleetConnectionCounts: FleetConnectionCounts(
        connectedServerCount: 0,
        totalServerCount: loadedProfiles.count,
        monitoredServerCount: loadedProfiles.filter {
          $0.id == resolvedProfileID || $0.fleetMonitoringEnabled
        }.count
      )
    )
    let activeEndpoint = activeProfile.activeEndpoint
    let effectiveActiveProfile = activeProfile.profile(
      using: activeEndpoint,
      includeStoredCredentials: EndpointFailoverCoordinator.shouldSendStoredCredentials(
        for: activeProfile,
        to: activeEndpoint
      )
    )
    self.client = TorrentBackendFactory.makeBackend(
      profile: effectiveActiveProfile,
      transport: transport
    )

    if let restoreRecoveryFailureDetail {
      showNotice(
        L10n.format(
          "Previous restore recovery failed: %@",
          restoreRecoveryFailureDetail
        ),
        style: .error
      )
    } else if didRecoverInterruptedRestore {
      showNotice(
        L10n.string("Recovered settings after an interrupted restore."),
        style: .warning
      )
    } else if restoreSafetyHold.holdAllAfterCorruptState {
      showNotice(
        L10n.string(
          "Post-restore safety hold data was unreadable; "
            + "holding connections and automation until reviewed."
        ),
        style: .warning
      )
    }

    if restoreSafetyHold.isProfileHeld(resolvedProfileID) {
      self.connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
    }

    if !pendingMigrations.isEmpty {
      showNotice(
        L10n.string(
          "Could not migrate RPC password to Keychain; preserving legacy credential until "
            + "Keychain is accessible."
        ),
        style: .error
      )
    } else if !failedLoadsByID.isEmpty {
      if let failure = failedLoadsByID[resolvedProfileID] {
        connectionState = .disconnected(failure.redactedMessage)
      }
      showNotice(
        L10n.string(
          "Could not read RPC password from Keychain. Re-enter password or check Keychain access."
        ),
        style: .error
      )
    }
    if let rssLoadError = rssLoadResult?.loadErrorMessage {
      showNotice(rssLoadError, style: .warning)
    }
    if !deferInteractiveStartup {
      syncAppearance()
    }
    syncLanguage(syncAppleLanguages: languageMode != .system)
    relativeDateReferenceMinute = Self.quantizedMinuteDate(nowProvider())
    syncFleetTelemetryCaches()

    if !hasCompletedInitialRSSLoad {
      startInitialRSSLoad(gate: rssInitialLoadGate)
    }

    if autoStartPolling {
      transferHistoryLoadTask = Task { @MainActor [weak self] in
        guard let self else { return }
        await self.transferHistoryStore.loadInitialArchiveIfNeeded()
        guard !Task.isCancelled else { return }
        let loaded = self.transferHistoryStore.history(for: self.selectedProfileID)
        if loaded != self.transferHistory {
          self.transferHistory = loaded
        }
      }
    }

    if autoStartPolling && !deferInteractiveStartup {
      startInteractiveServicesIfNeeded()
    }
  }

  static func makeForLaunch(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    deferInteractiveStartup: Bool = false,
    smokeUserDefaults: UserDefaults? = nil
  ) -> AppState {
    let config = AppLaunchConfiguration.from(environment: environment)
    guard config.isSmokeTest else {
      return AppState(deferInteractiveStartup: deferInteractiveStartup)
    }

    let isolatedProfile = ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000099") ?? UUID(),
      name: "Smoke Test (Isolated)",
      host: "smoke.invalid",
      port: 0,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      downloadDirPresets: []
    )

    return AppState(
      profiles: [isolatedProfile],
      selectedProfileID: isolatedProfile.id,
      userDefaults: smokeUserDefaults ?? config.makeUserDefaults(),
      autoStartPolling: false,
      notificationDeliverer: NoopNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: InMemoryCredentialStore(),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: nil,
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      batchOperationLogStore: InMemoryBatchOperationLogStore(),
      widgetSnapshotStore: nil,
      widgetCenterReloader: NoopWidgetCenterReloader()
    )
  }

  var isSmokeIsolatedForTesting: Bool {
    credentialStore is InMemoryCredentialStore
      && pushSecretStore is InMemoryCredentialStore
      && dockTileUpdater is NoopDockTileUpdater
      && launchAtLoginService is NoopLaunchAtLoginService
      && notificationDeliverer is NoopNotificationDeliverer
      && languageApplier is NoopLanguageApplier
      && transferHistoryStore is InMemoryTransferHistoryStore
      && batchOperationLogStore is InMemoryBatchOperationLogStore
      && widgetSnapshotStore == nil
      && widgetCenterReloader is NoopWidgetCenterReloader
      && pollingTask == nil
      && backgroundUpdateCheckTask == nil
      && !isUsingInAppUpdater
  }

  func makeBackend(for profile: ServerProfile) -> any TorrentBackend {
    TorrentBackendFactory.makeBackend(profile: profile, transport: rpcTransport)
  }

  var liveRPCClientForIntents: any TorrentBackend {
    client
  }

  /// Promotes a deferred headless process into a full interactive GUI session.
  func activateInteractiveSessionIfNeeded() {
    let wasDeferred = !isInteractiveSessionActive
    if wasDeferred {
      isInteractiveSessionActive = true
    }
    let reconciledProfile =
      wasDeferred ? reconcilePersistedSelectedProfileIfNeeded() : nil
    syncAppearance()
    if backgroundAutomationEnabled {
      startInteractiveServicesIfNeeded(reconciledProfile: reconciledProfile)
    } else if reconciledProfile != nil {
      let epoch = connectionEpoch
      Task { [weak self] in
        guard let self else { return }
        _ = await self.syncClientProfileIfNeeded(for: epoch)
      }
    }
  }

  private func reconcilePersistedSelectedProfileIfNeeded() -> ServerProfile? {
    guard
      let persistedID = userDefaults.string(forKey: Keys.selectedProfileID)
        .flatMap(UUID.init(uuidString:)),
      persistedID != selectedProfileID,
      let matchedProfile = profiles.first(where: { $0.id == persistedID })
    else {
      return nil
    }
    selectedProfileID = matchedProfile.id
    _ = resetActiveServerState(clearTorrentsAndUI: true)
    return matchedProfile
  }

  private func startInteractiveServicesIfNeeded(reconciledProfile: ServerProfile? = nil) {
    guard !hasStartedInteractiveServices else { return }
    hasStartedInteractiveServices = true
    installApplicationLifecycleObservers()
    reconcileWatchFolderMonitor(forceRestart: true)
    if backgroundAutomationEnabled {
      startRSSPollingScheduler()
    }
    let usingInAppUpdater = startInAppUpdaterIfNeeded()
    if !usingInAppUpdater && autoCheckForUpdates {
      startBackgroundUpdateChecks()
    }
    if reconciledProfile != nil {
      if restoreSafetyHold.isProfileHeld(selectedProfileID) {
        if !isOnboardingPresented {
          startPolling()
        } else {
          connectionState = .disconnected(
            L10n.string("Paused after restore. Review connection settings before reconnecting.")
          )
        }
        Task { [weak self] in
          await self?.refreshNotificationAuthorizationState()
        }
      } else {
        let epoch = connectionEpoch
        Task { [weak self] in
          guard let self else { return }
          guard await self.syncClientProfileIfNeeded(for: epoch) else { return }
          guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
          if !isOnboardingPresented {
            startPolling()
            if supportsCategories {
              await refreshCategories()
            }
          }
          await checkLocalDaemonStatus()
          await refreshNotificationAuthorizationState()
        }
      }
    } else {
      if !isOnboardingPresented {
        startPolling()
      }
      Task { [weak self] in
        if let self, self.supportsCategories, !self.isOnboardingPresented {
          await self.refreshCategories()
        }
        await self?.checkLocalDaemonStatus()
        await self?.refreshNotificationAuthorizationState()
      }
    }
  }
}
