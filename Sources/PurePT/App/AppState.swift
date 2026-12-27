import AppKit
import Foundation
import OSLog
import Observation
import PurePTCore
import SwiftUI

struct KeyboardScrollRequest: Equatable, Sendable {
  let torrentID: TorrentID
  let token: UInt64
}

enum PTSafeModeGuardError: LocalizedError, Equatable, Sendable {
  case blockedAdd(unsafeProtocols: [String])

  var errorDescription: String? {
    switch self {
    case .blockedAdd(let unsafeProtocols):
      if unsafeProtocols.isEmpty {
        return L10n.string(
          "Blocked adding unpaused torrent because PT Safe Mode could not be verified."
        )
      }
      return L10n.format(
        "Blocked adding unpaused torrent because PT Safe Mode could not disable %@.",
        unsafeProtocols.joined(separator: ", ")
      )
    }
  }
}

private final class NotificationObserverBag: @unchecked Sendable {
  private let lock = NSLock()
  private let center: NotificationCenter
  private var tokens: [NSObjectProtocol] = []

  init(center: NotificationCenter = .default) {
    self.center = center
  }

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return tokens.count
  }

  func replace(with newTokens: [NSObjectProtocol]) {
    let oldTokens: [NSObjectProtocol]
    lock.lock()
    oldTokens = tokens
    tokens = newTokens
    lock.unlock()
    for token in oldTokens {
      center.removeObserver(token)
    }
  }

  func removeAll() {
    replace(with: [])
  }

  deinit {
    removeAll()
  }
}

@MainActor
protocol ClipboardWriting: AnyObject {
  func copy(_ text: String) -> Bool
}

@MainActor
final class SystemClipboardWriter: ClipboardWriting {
  func copy(_ text: String) -> Bool {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
  }
}

@MainActor
final class NoopClipboardWriter: ClipboardWriting {
  func copy(_ text: String) -> Bool { true }
}

@MainActor
protocol ExternalURLOpening: AnyObject {
  func open(_ url: URL) -> Bool
}

@MainActor
final class SystemExternalURLOpener: ExternalURLOpening {
  func open(_ url: URL) -> Bool {
    NSWorkspace.shared.open(url)
  }
}

@MainActor
final class NoopExternalURLOpener: ExternalURLOpening {
  func open(_ url: URL) -> Bool { true }
}

enum PendingMainWindowSheet: Equatable, Sendable {
  case addTorrent
  case onboarding
  case updateCheck
  case keyboardShortcuts
  case feedback(FeedbackReportKind)
  case labelEditor(Set<TorrentID>)
  case moveData(Set<TorrentID>)
  case diskReclaimer
  case createTorrent
  case rssManager
  case trackerEditor(TrackerEditorRequest)
  case batchTrackerReplace(Set<TorrentID>)
  case removal(PendingRemovalRequest)
  case pauseConfirmation(PendingPauseConfirmation)
  case quickSwitcher
}

struct PendingFleetJumpTarget: Equatable, Sendable {
  let profileID: UUID
  let torrentID: TorrentID
  let openInspector: Bool
}

enum PendingPauseConfirmation: Identifiable, Equatable, Sendable {
  case single(torrentID: TorrentID)
  case batch(torrentIDs: [TorrentID])
  case all

  var id: String {
    switch self {
    case .single(let torrentID):
      return "single-\(torrentID)"
    case .batch:
      return "batch"
    case .all:
      return "all"
    }
  }
}

struct ResolvedPauseConfirmation: Equatable, Sendable {
  let runningTargets: [Torrent]
  let protectedTargets: [Torrent]
  let nonProtectedTargets: [Torrent]
}

struct PendingRemovalRequest: Identifiable, Equatable, Sendable {
  let id: UUID
  let torrentIDs: [TorrentID]
  let defaultDeleteLocalData: Bool
  let reclaimConnectionEpoch: Int?

  init(
    id: UUID = UUID(),
    torrentIDs: [TorrentID],
    defaultDeleteLocalData: Bool = false,
    reclaimConnectionEpoch: Int? = nil
  ) {
    self.reclaimConnectionEpoch = reclaimConnectionEpoch
    self.id = id
    self.torrentIDs = torrentIDs
    self.defaultDeleteLocalData = defaultDeleteLocalData
  }

  var isBatch: Bool { torrentIDs.count > 1 }
}

enum BatchLabelMembership: Equatable, Sendable {
  case none
  case partial
  case all
}

enum ConnectionState: Equatable, Sendable {
  case connecting
  case connected
  case disconnected(String)

  var isConnected: Bool {
    if case .connected = self { return true }
    return false
  }

  var errorMessage: String? {
    if case .disconnected(let message) = self { return message }
    return nil
  }
}

enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
  case servers
  case daemon
  case bandwidth
  case ptSafety
  case general

  var id: String { rawValue }

  var titleKey: String {
    switch self {
    case .servers: return "Servers"
    case .daemon: return "Daemon"
    case .bandwidth: return "Bandwidth"
    case .ptSafety: return "PT Safety"
    case .general: return "General"
    }
  }

  var symbolName: String {
    switch self {
    case .servers: return "server.rack"
    case .daemon: return "network"
    case .bandwidth: return "speedometer"
    case .ptSafety: return "checkmark.shield"
    case .general: return "gearshape"
    }
  }

  /// Returns the localized tab title for the specified language mode.
  func localizedTitle(for languageMode: AppLanguageMode = L10n.languageMode) -> String {
    L10n.string(titleKey, locale: languageMode.localeIdentifier)
  }
}

struct ActionNotice: Identifiable, Equatable, Sendable {
  enum Style: Equatable, Sendable {
    case info
    case success
    case warning
    case error
  }

  let id = UUID()
  let message: String
  let style: Style
}

enum UpdateCheckState: Equatable, Sendable {
  case idle
  case checking
  case updateAvailable(UpdateReleaseInfo)
  case upToDate(currentVersion: SemanticVersion, latestVersion: SemanticVersion)
  case failed(String)
}

struct AppLaunchConfiguration: Equatable, Sendable {
  static let smokeTestEnvKey = "PUREPT_SMOKE_TEST"
  static let smokeDefaultsSuiteEnvKey = "PUREPT_SMOKE_DEFAULTS_SUITE"

  let isSmokeTest: Bool
  let smokeDefaultsSuiteName: String?

  static func from(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> AppLaunchConfiguration {
    let rawFlag = environment[smokeTestEnvKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let isSmoke = rawFlag == "1" || rawFlag == "true" || rawFlag == "yes"
    guard isSmoke else {
      return AppLaunchConfiguration(isSmokeTest: false, smokeDefaultsSuiteName: nil)
    }

    let rawSuite = environment[smokeDefaultsSuiteEnvKey]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let suiteName: String
    if let rawSuite, !rawSuite.isEmpty {
      suiteName = rawSuite
    } else {
      suiteName = "com.purept.smoke.\(UUID().uuidString)"
    }
    return AppLaunchConfiguration(isSmokeTest: true, smokeDefaultsSuiteName: suiteName)
  }

  func makeUserDefaults() -> UserDefaults {
    guard isSmokeTest, let smokeDefaultsSuiteName,
      let suiteDefaults = UserDefaults(suiteName: smokeDefaultsSuiteName)
    else {
      return .standard
    }
    suiteDefaults.removePersistentDomain(forName: smokeDefaultsSuiteName)
    return suiteDefaults
  }

  /// Returns true when macOS launched the `.app` bundle for a background/headless action
  /// (for example Shortcuts with `openAppWhenRun = false`), unless a file/URL open is pending.
  static func isHeadlessBackgroundLaunch(
    isAppBundle: Bool,
    isSmokeTest: Bool,
    activationPolicy: NSApplication.ActivationPolicy,
    launchIsDefault: Bool?,
    isAppActive: Bool,
    hasPendingOpenURLs: Bool
  ) -> Bool {
    guard isAppBundle, !isSmokeTest, !hasPendingOpenURLs else {
      return false
    }
    return activationPolicy != .regular || (launchIsDefault == false && !isAppActive)
  }

  /// Returns true when launch should promote the process to `.regular` Dock/menu activation.
  static func shouldSetRegularActivationPolicyOnLaunch(
    isAppBundle: Bool,
    isSmokeTest: Bool,
    activationPolicy: NSApplication.ActivationPolicy,
    launchIsDefault: Bool?,
    isAppActive: Bool,
    hasPendingOpenURLs: Bool
  ) -> Bool {
    if isSmokeTest || !isAppBundle {
      return true
    }
    if isHeadlessBackgroundLaunch(
      isAppBundle: isAppBundle,
      isSmokeTest: isSmokeTest,
      activationPolicy: activationPolicy,
      launchIsDefault: launchIsDefault,
      isAppActive: isAppActive,
      hasPendingOpenURLs: hasPendingOpenURLs
    ) {
      return false
    }
    return activationPolicy != .regular
  }
}

@Observable
@MainActor
final class TorrentRowSelectionState {
  var isSelected: Bool

  init(isSelected: Bool = false) {
    self.isSelected = isSelected
  }
}

@MainActor
final class TorrentSelectionObservationStore {
  private var states: [TorrentID: TorrentRowSelectionState] = [:]
  private var selectedIDs: Set<TorrentID> = []
  internal private(set) var pruneMutationCountForTesting: Int = 0

  func state(for torrentID: TorrentID) -> TorrentRowSelectionState {
    if let existing = states[torrentID] {
      return existing
    }
    let created = TorrentRowSelectionState(isSelected: selectedIDs.contains(torrentID))
    states[torrentID] = created
    return created
  }

  func updateSelection(oldValue: Set<TorrentID>, newValue: Set<TorrentID>) {
    selectedIDs = newValue
    let changed = oldValue.symmetricDifference(newValue)
    for id in changed {
      states[id]?.isSelected = newValue.contains(id)
    }
  }

  func prune(removedIDs: [TorrentID]) {
    guard !removedIDs.isEmpty else { return }
    var mutated = false
    for id in removedIDs {
      if selectedIDs.remove(id) != nil {
        mutated = true
      }
      if states.removeValue(forKey: id) != nil {
        mutated = true
      }
    }
    if mutated {
      pruneMutationCountForTesting += 1
    }
  }

  func prune(retaining isValid: (TorrentID) -> Bool) {
    var mutated = false
    if !selectedIDs.isEmpty {
      let staleSelected = selectedIDs.filter { !isValid($0) }
      if !staleSelected.isEmpty {
        selectedIDs.subtract(staleSelected)
        mutated = true
      }
    }
    if !states.isEmpty {
      let staleKeys = states.keys.filter { !isValid($0) }
      if !staleKeys.isEmpty {
        for key in staleKeys {
          states.removeValue(forKey: key)
        }
        mutated = true
      }
    }
    if mutated {
      pruneMutationCountForTesting += 1
    }
  }

  func prune(validIDs: Set<TorrentID>) {
    prune(retaining: { validIDs.contains($0) })
  }
}

enum CredentialSaveStatus: Equatable, Sendable {
  case saved
  case skippedUnchangedDueToLoadFailure
  case failed(String)

  var isFailure: Bool {
    if case .failed = self {
      return true
    }
    return false
  }

  var errorMessage: String? {
    if case .failed(let message) = self {
      return message
    }
    return nil
  }
}

@Observable
@MainActor
final class AppState {
  // MARK: - Persisted Settings
  var profiles: [ServerProfile] {
    didSet {
      persistProfiles()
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

  var ptSafeModeEnabled: Bool {
    didSet {
      userDefaults.set(ptSafeModeEnabled, forKey: Keys.ptSafeModeEnabled)
      guard connectionState.isConnected else { return }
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
        cachedReclaimReport = nil
        cancelActiveReclaimReportBuild()
        rebuildHitAndRunEvaluations()
        invalidateFilteredTorrentsCache()
        syncStructuralSummaryCaches()
        reconcileInspectedSelection()
        pushEventTracker.rebaselineHitAndRunStatuses(torrents, policy: hitAndRunPolicy)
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
    didSet {
      persistWatchFolderSettings()
      if watchFolderSettings != oldValue {
        reconcileWatchFolderMonitor()
      }
    }
  }

  var notificationSettings: NotificationSettings {
    didSet {
      persistNotificationSettings()
      if notificationSettings.isEnabled && !oldValue.isEnabled {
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

  var pushTestResultsByChannelID: [UUID: PushDeliveryResult] = [:]
  var pushTestingChannelIDs: Set<UUID> = []
  var lastPushDeliveryError: String?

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
  var activeQuotaAlerts: [TrackerQuotaAlert] = []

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
      if !suppressTorrentsDidSetRebuild {
        rebuildTorrentIndexesAndDerivedCaches(previous: oldValue)
      }
    }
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
  private(set) var selectedTorrentFilesID: TorrentID?
  private(set) var selectedTorrentFilesIdentityKey: String?
  var isLoadingSelectedTorrentFiles: Bool = false
  var selectedTorrentPeers: [TorrentPeer] = []
  private(set) var selectedTorrentPeersIdentityKey: String?
  var selectedTorrentPieceMap: TorrentPieceMap?
  private(set) var selectedTorrentPieceMapIdentityKey: String?
  var isLoadingSelectedTorrentPieceMap: Bool = false
  private(set) var currentBackoffDelay: TimeInterval?
  var localDaemonStatus: DaemonManager.LocalDaemonStatus = .unknown
  var isStartingLocalDaemon: Bool = false
  var isRefreshing: Bool = false
  private(set) var pendingActionTorrentIDs: Set<TorrentID> = []
  var lastUpdatedAt: Date?
  private(set) var relativeDateReferenceMinute: Date = AppState.quantizedMinuteDate(Date())
  var globalThroughputHistory = ThroughputRingBuffer()
  var inspectedTorrentThroughputHistory = ThroughputRingBuffer()
  private(set) var inspectedTorrentHistoryID: TorrentID?
  private(set) var inspectedTorrentHistoryIdentityKey: String?

  // MARK: - UI State
  var sidebarFilter: SidebarFilter = .status(.all) {
    didSet {
      if sidebarFilter != oldValue {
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
  var isFleetOverviewActive: Bool = false
  var isQuickSwitcherPresented: Bool = false
  var isRefreshingFleet: Bool = false
  var backgroundFleetSnapshots: [UUID: FleetServerSnapshot] = [:] {
    didSet {
      if backgroundFleetSnapshots != oldValue {
        syncFleetTelemetryCaches()
        fleetSearchRevision &+= 1
      }
    }
  }
  private(set) var activeServerTelemetry: FleetServerTelemetry
  private(set) var fleetConnectionCounts: FleetConnectionCounts
  private(set) var fleetSearchRevision: UInt64 = 0
  // Quick Switcher ranks by activity. Keep rate-only updates off Fleet Overview's sync search.
  private(set) var fleetActivityRevision: UInt64 = 0
  @ObservationIgnored private var profilesByID: [UUID: ServerProfile] = [:]
  @ObservationIgnored private var cachedActiveFleetSummaries: [FleetTorrentSummary]?
  @ObservationIgnored private var activeFleetSummariesGeneration: UInt64 = 0
  @ObservationIgnored internal private(set) var activeFleetSummaryBuildCountForTesting: Int = 0
  var pendingJumpTarget: PendingFleetJumpTarget?
  @ObservationIgnored private var lastAppliedFleetSequenceByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored private var lastSuccessfulRefreshAt: Date?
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
  private struct FrozenTorrentRowKey: Hashable {
    let id: TorrentID
    let transmissionID: Int?

    init(_ torrent: Torrent) {
      self.id = torrent.id
      self.transmissionID = torrent.transmissionID
    }
  }

  private(set) var isTorrentListHovered: Bool = false
  private(set) var isTorrentContextMenuOpen: Bool = false
  @ObservationIgnored private var frozenTorrentOrderKeys: [FrozenTorrentRowKey]?
  @ObservationIgnored private var lastInspectedTorrentID: TorrentID?
  @ObservationIgnored private var lastInspectedTorrentIdentityKey: String?
  var contextMenuHighlightedTorrentID: TorrentID?
  var searchFocusRequestID: Int = 0
  var isSearchFieldFocused: Bool = false
  private(set) var searchDismissGeneration: Int = 0
  @ObservationIgnored
  let selectionObservationStore = TorrentSelectionObservationStore()

  func rowSelectionState(for torrentID: TorrentID) -> TorrentRowSelectionState {
    selectionObservationStore.state(for: torrentID)
  }

  static func quantizedMinuteDate(_ date: Date) -> Date {
    let seconds = floor(date.timeIntervalSince1970 / 60.0) * 60.0
    return Date(timeIntervalSince1970: seconds)
  }

  private(set) var selectedLabelsRevision: UInt64 = 0
  @ObservationIgnored private var cachedSelectedLabelIndex: BatchLabelIndex?

  private func invalidateSelectedLabelsCache() {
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
  @ObservationIgnored private var keyboardScrollToken: UInt64 = 0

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
  private(set) var launchAtLoginStatus: LaunchAtLoginStatus = .unavailable
  var isLaunchAtLoginEnabled: Bool { launchAtLoginStatus.isEnabled }
  var isAddTorrentSheetPresented: Bool = false
  var pendingTorrentFileURL: URL?
  var pendingTorrentFromWatchFolder: Bool = false
  var pendingMagnetURL: String?
  var pendingAddTorrentPrefill: AddTorrentURLPrefill?
  var watchFolderStatus: WatchFolderStatus = .inactive
  var notificationAuthorizationState: NotificationAuthorizationState = .notDetermined
  var pendingRemoval: PendingRemovalRequest?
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
  var pendingPauseConfirmation: PendingPauseConfirmation?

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
  var isDiskReclaimerPresented: Bool = false
  var isCreateTorrentSheetPresented: Bool = false
  var isRSSManagerPresented: Bool = false
  var rssFeeds: [RSSFeed] = []
  private(set) var hasCompletedInitialRSSLoad: Bool = false
  private(set) var hasPendingRSSSave: Bool = false
  private(set) var lastRSSPersistErrorMessage: String?
  var rssPreviewItemsByFeedID: [UUID: [RSSFeedItem]] = [:]
  var inFlightRSSFeedIDs: Set<UUID> = []
  var isPollingAllRSSFeeds: Bool = false
  var trackerEditorRequest: TrackerEditorRequest?
  var isBatchTrackerReplaceSheetPresented: Bool = false
  var batchTrackerReplaceTargetIDs: Set<TorrentID> = []
  var isUpdateSheetPresented: Bool = false
  var isKeyboardShortcutsPresented: Bool = false
  var feedbackSheetKind: FeedbackReportKind?
  private(set) var isMainWindowOpen: Bool = true
  private var pendingMainWindowSheet: PendingMainWindowSheet?
  var hasPendingMainWindowSheet: Bool {
    pendingMainWindowSheet != nil || !queuedAddTorrentRequests.isEmpty
  }
  var queuedAddTorrentCount: Int { queuedAddTorrentRequests.count }
  private(set) var lastRPCErrorCategory: DiagnosticErrorCategory = .none
  var updateCheckState: UpdateCheckState = .idle
  var autoCheckForUpdates: Bool {
    didSet {
      userDefaults.set(autoCheckForUpdates, forKey: Keys.autoCheckForUpdates)
      syncInAppUpdaterPreferences()
      reconcileBackgroundUpdateScheduler()
    }
  }
  var updateCheckFrequency: UpdateCheckFrequency {
    didSet {
      userDefaults.set(updateCheckFrequency.rawValue, forKey: Keys.updateCheckFrequency)
      syncInAppUpdaterPreferences()
      reconcileBackgroundUpdateScheduler()
    }
  }
  var lastUpdateCheckAt: Date? {
    didSet {
      if let lastUpdateCheckAt {
        userDefaults.set(lastUpdateCheckAt.timeIntervalSince1970, forKey: Keys.lastUpdateCheckAt)
      } else {
        userDefaults.removeObject(forKey: Keys.lastUpdateCheckAt)
      }
    }
  }
  var skippedUpdateVersion: String? {
    didSet {
      let normalized = UpdateSchedulePolicy.normalizedVersionKey(skippedUpdateVersion)
      if normalized != skippedUpdateVersion {
        skippedUpdateVersion = normalized
        return
      }
      if let normalized {
        userDefaults.set(normalized, forKey: Keys.skippedUpdateVersion)
      } else {
        userDefaults.removeObject(forKey: Keys.skippedUpdateVersion)
      }
    }
  }
  var remindLaterUntil: Date? {
    didSet {
      if let remindLaterUntil {
        userDefaults.set(remindLaterUntil.timeIntervalSince1970, forKey: Keys.remindLaterUntil)
      } else {
        userDefaults.removeObject(forKey: Keys.remindLaterUntil)
      }
    }
  }
  private(set) var isBackgroundCheckingForUpdates: Bool = false
  private(set) var isUsingInAppUpdater: Bool = false
  private(set) var canCheckForInAppUpdates: Bool = false
  var canCheckForUpdates: Bool {
    if isUsingInAppUpdater {
      return canCheckForInAppUpdates
    }
    return updateCheckState != .checking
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

  // MARK: - Private Infrastructure
  static let fullResyncIntervalTicks: Int = 20
  static let maxDeltaSyncAge: TimeInterval = 45.0

  private var client: any TorrentBackend
  private let userDefaults: UserDefaults
  private let credentialStore: any CredentialStoring
  private let profileStore: PurePTStore
  private let pushSecretStore: any PushSecretStoring
  private let pushDispatcher: PushNotificationDispatcher
  private let launchAtLoginService: any LaunchAtLoginManaging
  private let rpcTransport: (any RPCTransport)?
  private let watchFolderMonitor: WatchFolderMonitor
  private let notificationDeliverer: any UserNotificationDelivering
  private let dockTileUpdater: any DockTileUpdating
  private let appearanceApplier: any AppAppearanceApplying
  private let languageApplier: any AppLanguageApplying
  private let updateChecker: any UpdateChecking
  @ObservationIgnored private var inAppUpdater: (any InAppUpdating)?
  private let clipboardWriter: any ClipboardWriting
  private let externalURLOpener: any ExternalURLOpening
  private let localFileOpener: any LocalFileOpening
  private let diagnosticsEnvironmentProvider: @Sendable () -> DiagnosticsEnvironment
  private let trashFileHandler: @Sendable (URL) throws -> Void
  let nowProvider: @Sendable () -> Date
  private let backgroundAutomationEnabled: Bool
  private(set) var isInteractiveSessionActive: Bool
  @ObservationIgnored private var hasStartedInteractiveServices: Bool = false
  @ObservationIgnored private var pollingTask: Task<Void, Never>?
  @ObservationIgnored private var rssPollingTask: Task<Void, Never>?
  @ObservationIgnored private let rssFeedStore: RSSFeedStore
  @ObservationIgnored private let rssFeedFetcher: RSSFeedFetcher
  @ObservationIgnored private var rssLoadTask: Task<Void, Never>?
  @ObservationIgnored private var initialRSSLoad: RSSFeedStore.PendingLoad?
  @ObservationIgnored private var deletedBeforeInitialRSSLoad: Set<UUID> = []
  // Distinguish credential-only URL changes without retaining secrets in import snapshots.
  @ObservationIgnored private var rssFeedURLRevisions: [UUID: UUID] = [:]
  @ObservationIgnored private var rssPersistGeneration: UInt64 = 0
  @ObservationIgnored private var pendingRSSWriteGeneration: UInt64?
  private var pendingRSSURLChanges: [UUID: RSSFeedStore.URLChange] = [:]
  @ObservationIgnored private var profileSwitchTask: Task<Void, Never>?
  @ObservationIgnored private var profileMetadataSyncTask: Task<Void, Never>?
  @ObservationIgnored private var isLabelMutationInFlight: Bool = false
  @ObservationIgnored private var labelMutationWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var isPollingDesired: Bool = false
  @ObservationIgnored private var syncedClientProfileEpoch: Int = 0
  @ObservationIgnored private var syncedClientProfileBinding: BackendProfileBinding?
  internal var activeClientForTesting: any TorrentBackend { client }
  @ObservationIgnored private var lastRefreshStartedEpoch: Int = -1
  @ObservationIgnored private var refreshGeneration: UInt64 = 0
  @ObservationIgnored private var pendingForceFullSync: Bool = false
  @ObservationIgnored private var pendingForceSessionFetch: Bool = false
  @ObservationIgnored var beforeRefreshSessionStateForTesting: (@MainActor () async -> Void)?
  @ObservationIgnored private var activeQBitSyncCount: Int = 0
  @ObservationIgnored private(set) var lastSuccessfulSyncAt: Date?
  @ObservationIgnored private var lastSyncedSessionState: BackendSessionSyncState?
  @ObservationIgnored private var backgroundUpdateCheckTask: Task<Void, Never>?
  @ObservationIgnored private var portTestTask: Task<Void, Never>?
  @ObservationIgnored private var inspectorDetailsTask: Task<Void, Never>?
  @ObservationIgnored private var noticeDismissTask: Task<Void, Never>?
  @ObservationIgnored private var hasAttemptedLaunchUpdateCheck: Bool = false
  @ObservationIgnored private var activeUpdateCheckIsManual: Bool = false
  @ObservationIgnored private(set) var connectionEpoch: Int = 0
  @ObservationIgnored private var sessionConfigGeneration: Int = 0
  @ObservationIgnored private var inspectorDetailsGeneration: Int = 0
  @ObservationIgnored private var pollTickCount: Int = 0
  @ObservationIgnored private var hasCompletedFullTorrentSync: Bool = false
  @ObservationIgnored private var deltaTicksSinceFullSync: Int = 0
  @ObservationIgnored private var pollingBackoff = PollingBackoffPolicy()
  @ObservationIgnored private let fleetMonitor: FleetMonitor
  @ObservationIgnored private var fleetControlTask: Task<Void, Never>?
  @ObservationIgnored private var hasConfiguredFleetMonitorCallback = false
  @ObservationIgnored private var pendingCredentialMigrationIDs: Set<UUID> = []
  @ObservationIgnored private var pendingCredentialSaveIDs: Set<UUID> = []
  private(set) var failedCredentialLoadIDs: Set<UUID> = []
  @ObservationIgnored private var suppressPendingCredentialRetryInPersist: Bool = false
  @ObservationIgnored private var portTestGeneration: Int = 0
  @ObservationIgnored private var lastTestedPeerPort: Int?
  @ObservationIgnored private var nonTestingPortReachability: PortReachability = .unknown
  @ObservationIgnored private var torrentsByID: [TorrentID: Torrent] = [:]
  @ObservationIgnored var torrentDeltaIdentityIndex: TorrentDeltaIdentityIndex?
  @ObservationIgnored
  private var torrentSearchIndex = TorrentSearchIndex(localeIdentifier: L10n.currentLocale)
  @ObservationIgnored var hitAndRunEvaluationsByID: [TorrentID: HitAndRunEvaluation] = [:]
  @ObservationIgnored private var cachedProtectedTorrentCount: Int = 0
  struct SidebarFilterCounts: Equatable, Sendable {
    var all: Int = 0
    var active: Int = 0
    var downloading: Int = 0
    var seeding: Int = 0
    var hitAndRun: Int = 0
    var paused: Int = 0
    var errors: Int = 0

    func count(for filter: TorrentFilter) -> Int {
      switch filter {
      case .all: return all
      case .active: return active
      case .downloading: return downloading
      case .seeding: return seeding
      case .hitAndRun: return hitAndRun
      case .paused: return paused
      case .errors: return errors
      }
    }
  }

  private(set) var filterCounts = SidebarFilterCounts()
  private(set) var trackerGroups: [TrackerGroup] = []
  private(set) var labelGroups: [LabelGroup] = []
  private(set) var knownLabels: [String] = []
  private(set) var discoveredDownloadDirs: [DiscoveredDownloadDirectory] = []
  private(set) var hasAnyTorrents: Bool = false
  private(set) var hasSelectedTorrents: Bool = false
  private(set) var hasFilteredTorrents: Bool = false
  private(set) var allSelectedTorrentsPaused: Bool = false
  private(set) var removalSafetyRevision: UInt64 = 0
  private(set) var hitAndRunWarningRevision: UInt64 = 0
  @ObservationIgnored private var untrackedTorrents: [Torrent] = []
  @ObservationIgnored private var cachedRemovalSafetyFingerprint:
    (revision: UInt64, fingerprint: RemovalSafetyKey.PayloadFingerprint)?
  @ObservationIgnored internal private(set) var removalSafetyFingerprintRecomputeCountForTesting = 0
  struct ReclaimReportRequestKey: Equatable, Sendable {
    let profileID: UUID
    let connectionEpoch: Int
    let payloadGroupingRevision: UInt64
    let reclaimInputsRevision: UInt64
    let criteria: ReclaimCriteria
    let hitAndRunPolicy: HitAndRunPolicy
    let referenceNow: Date
  }

  private struct CachedPayloadGroups {
    let profileID: UUID
    let connectionEpoch: Int
    let revision: UInt64
    let groupsByTorrentID: [TorrentID: TorrentID]
  }

  private struct CachedReclaimReport {
    let key: ReclaimReportRequestKey
    let report: ReclaimReport
  }

  private struct ReclaimBuildOutput: Sendable {
    let report: ReclaimReport?
    let payloadGroups: [TorrentID: TorrentID]?
    let didBuildPayloadGroups: Bool
  }

  private struct ActiveReclaimReportBuild {
    let token: UInt64
    let key: ReclaimReportRequestKey
    let task: Task<ReclaimBuildOutput, Never>
  }

  private struct CachedSeedingAnalytics {
    let locale: String
    let snapshot: SeedingAnalyticsSnapshot
  }

  private(set) var payloadGroupingRevision: UInt64 = 0
  private(set) var reclaimInputsRevision: UInt64 = 0
  @ObservationIgnored private var cachedDerivedSummary: DerivedTorrentSummary?
  private typealias PayloadGroupingTask = Task<[TorrentID: TorrentID]?, Never>
  @ObservationIgnored private var activePayloadGrouping: PayloadGroupingTask?
  @ObservationIgnored private var cachedPayloadGroups: CachedPayloadGroups?
  @ObservationIgnored private var cachedDirectorySuggestions:
    (inputs: DirectorySuggestionInputs, values: [DownloadDirectorySuggestion])?
  @ObservationIgnored private var cachedReclaimReport: CachedReclaimReport?
  @ObservationIgnored private var activeReclaimBuild: ActiveReclaimReportBuild?
  @ObservationIgnored private var nextReclaimBuildToken: UInt64 = 0
  @ObservationIgnored var payloadGroupingHookForTesting: (@Sendable () async -> Void)?
  static let transferHistoryRecordInterval: TimeInterval = 60
  static let transferHistoryByteDeltaThreshold: Int64 = 10 * 1_048_576
  static let transferHistoryMinByteDeltaInterval: TimeInterval = 30
  static let quotaAlertMinRecomputeInterval: TimeInterval = 30
  @ObservationIgnored private var cachedSeedingAnalytics: CachedSeedingAnalytics?
  @ObservationIgnored private var lastQuotaAlertsRecomputedAt: Date?
  @ObservationIgnored private var quotaAlertsDeferredByCooldown: Bool = false
  @ObservationIgnored private var cachedFilteredTorrents: [Torrent]?
  @ObservationIgnored private var cachedFilteredTorrentIDSet: Set<TorrentID>?
  @ObservationIgnored private var cachedSelectedTorrents: [Torrent]?
  @ObservationIgnored private var suppressTorrentsDidSetRebuild: Bool = false
  @ObservationIgnored private var activeManualRefreshCount: Int = 0
  @ObservationIgnored private var lastPollCompletedAt: Date?
  @ObservationIgnored private var inFlightActionKeys: Set<InFlightActionKey> = []
  @ObservationIgnored
  private var activeOptimisticTorrentOverlays: [TorrentID: OptimisticTorrentOverlay] = [:]
  @ObservationIgnored private var activeOptimisticFileWanted: [TorrentID: [Int: Bool]] = [:]
  @ObservationIgnored private var activeOptimisticFilePriority: [TorrentID: [Int: Int]] = [:]
  @ObservationIgnored internal private(set) var derivedSummaryRecomputeCountForTesting: Int = 0
  @ObservationIgnored private(set) var directorySummaryRecomputeCountForTesting = 0
  @ObservationIgnored private(set) var directorySuggestionsRecomputeCountForTesting = 0
  @ObservationIgnored internal private(set) var filteredTorrentsRecomputeCountForTesting: Int = 0
  @ObservationIgnored internal private(set) var reclaimReportRecomputeCountForTesting: Int = 0
  @ObservationIgnored internal private(set) var payloadGroupsRebuildCountForTesting: Int = 0
  @ObservationIgnored internal private(set) var reclaimReportStaleRejectCountForTesting: Int = 0
  @ObservationIgnored internal private(set) var reclaimReportCoalesceCountForTesting: Int = 0
  @ObservationIgnored internal private(set) var reclaimReportCancelCountForTesting: Int = 0
  @ObservationIgnored
  internal var reclaimReportBuildHookForTesting:
    (
      @Sendable (
        ReclaimReportRequestKey, [Torrent], HitAndRunPolicy, [TorrentID: HitAndRunEvaluation],
        [TorrentID: TorrentID]?
      ) async -> ReclaimReport
    )?
  @ObservationIgnored internal private(set) var seedingAnalyticsRecomputeCountForTesting: Int = 0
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
  @ObservationIgnored private let lifecycleObserverBag = NotificationObserverBag()
  @ObservationIgnored private let workspaceObserverBag = NotificationObserverBag(
    center: NSWorkspace.shared.notificationCenter
  )
  @ObservationIgnored private var isUpdateCheckInFlight: Bool = false
  @ObservationIgnored private var updateCheckWaiters: [CheckedContinuation<Void, Never>] = []

  var updateCheckWaiterCountForTesting: Int {
    updateCheckWaiters.count
  }
  internal var activeLifecycleObserverCountForTesting: Int { lifecycleObserverBag.count }

  private enum QueuedAddTorrentSource: Equatable {
    case torrentFile(url: URL, fromWatchFolder: Bool)
    case magnet(String)
    case urlPrefill(AddTorrentURLPrefill)

    var isFromWatchFolder: Bool {
      if case .torrentFile(_, let fromWatchFolder) = self { return fromWatchFolder }
      return false
    }
  }
  @ObservationIgnored private var notificationTracker = NotificationEventTracker()
  @ObservationIgnored private var pushEventTracker = PushNotificationEventTracker()
  @ObservationIgnored private var lastDiskSpaceAlertCheckAt: Date?
  @ObservationIgnored private var diskSpaceCheckTask: Task<Void, Never>?
  @ObservationIgnored private var diskSpaceCheckToken: UUID?
  @ObservationIgnored private var activePushDispatchTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private let transferHistoryStore: any TransferHistoryStoring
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
  @ObservationIgnored private var transferHistoryLoadTask: Task<Void, Never>?
  @ObservationIgnored private var lastTransferHistoryRecordedAt: Date?
  @ObservationIgnored private var lastTransferHistoryHourStart: Date?
  @ObservationIgnored private var lastTransferHistoryTotalUploaded: Int64?
  @ObservationIgnored private var lastTransferHistoryTotalDownloaded: Int64?
  @ObservationIgnored private var quotaAlertsNeedsRecompute: Bool = true
  @ObservationIgnored private var mainWindowOpener: (@MainActor () -> Void)?
  @ObservationIgnored private var queuedAddTorrentRequests: [QueuedAddTorrentSource] = []
  @ObservationIgnored private var pendingWatchImports: [PendingWatchImport] = []
  @ObservationIgnored private var isFlushingPendingAutoAdds: Bool = false
  @ObservationIgnored private var watchFolderGeneration: Int = 0
  @ObservationIgnored private var lastConfiguredWatchFolderPath: String?

  private enum Keys {
    static let profiles = AppPersistenceKeys.profiles
    static let selectedProfileID = AppPersistenceKeys.selectedProfileID
    static let pollingInterval = "PurePT.pollingInterval"
    static let fleetPollingInterval = "PurePT.fleetPollingInterval"
    static let pausePollingInBackground = "PurePT.pausePollingInBackground"
    static let ptSafeModeEnabled = AppPersistenceKeys.ptSafeModeEnabled
    static let confirmBeforeDelete = "PurePT.confirmBeforeDelete"
    static let hitAndRunPolicy = AppPersistenceKeys.hitAndRunPolicy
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
    static let hasCompletedOnboarding = "PurePT.hasCompletedOnboarding"
    static let autoCheckForUpdates = "PurePT.autoCheckForUpdates"
    static let updateCheckFrequency = "PurePT.updateCheckFrequency"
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
    widgetSnapshotStore: WidgetSnapshotStore? = nil,
    widgetCenterReloader: (any WidgetCenterReloading)? = nil
  ) {
    self.mainWindowOpener = mainWindowOpener
    self.widgetSnapshotStore =
      widgetSnapshotStore ?? (autoStartPolling ? WidgetSnapshotStore() : nil)
    self.widgetCenterReloader =
      widgetCenterReloader
      ?? (autoStartPolling ? LiveWidgetCenterReloader() : NoopWidgetCenterReloader())
    self.userDefaults = userDefaults
    self.rpcTransport = transport
    self.fleetMonitor = FleetMonitor(transport: transport)
    self.transferHistoryStore =
      transferHistoryStore
      ?? (autoStartPolling
        ? FileTransferHistoryStore(loadSynchronously: false)
        : InMemoryTransferHistoryStore())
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
    let resolvedRSSStore = RSSFeedStore(
      userDefaults: userDefaults,
      userDefaultsKey: Keys.rssFeeds,
      credentialStore: resolvedRSSCredentialStore,
      fileURL: rssFileURL ?? (autoStartPolling ? RSSFeedStore.defaultFileURL() : nil)
    )
    self.rssFeedStore = resolvedRSSStore
    self.rssFeedFetcher = RSSFeedFetcher(
      transport: rssHTTPTransport ?? RSSFeedFetcher.makeDefaultTransport()
    )
    let rssLoadResult: RSSFeedLoadResult?
    if resolvedRSSStore.isFileBacked {
      self.rssFeeds = []
      self.hasCompletedInitialRSSLoad = false
      rssLoadResult = nil
    } else {
      let loaded = resolvedRSSStore.loadFeedsResult()
      self.rssFeeds = loaded.feeds
      self.hasCompletedInitialRSSLoad = true
      rssLoadResult = loaded
    }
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
    self.watchFolderMonitor = watchFolderMonitor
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
    self.autoCheckForUpdates =
      userDefaults.object(forKey: Keys.autoCheckForUpdates) as? Bool ?? true
    if let rawFrequency = userDefaults.string(forKey: Keys.updateCheckFrequency),
      let frequency = UpdateCheckFrequency(rawValue: rawFrequency)
    {
      self.updateCheckFrequency = frequency
    } else {
      self.updateCheckFrequency = .daily
    }
    if let timestamp = userDefaults.object(forKey: Keys.lastUpdateCheckAt) as? Double {
      self.lastUpdateCheckAt = Date(timeIntervalSince1970: timestamp)
    } else {
      self.lastUpdateCheckAt = nil
    }
    self.skippedUpdateVersion = UpdateSchedulePolicy.normalizedVersionKey(
      userDefaults.string(forKey: Keys.skippedUpdateVersion)
    )
    if let timestamp = userDefaults.object(forKey: Keys.remindLaterUntil) as? Double {
      self.remindLaterUntil = Date(timeIntervalSince1970: timestamp)
    } else {
      self.remindLaterUntil = nil
    }
    let loadedProfiles: [ServerProfile]
    let pendingMigrations: Set<UUID>
    let failedLoads: Set<UUID>
    if let profiles, !profiles.isEmpty {
      loadedProfiles = profiles
      pendingMigrations = []
      failedLoads = []
    } else {
      let result = Self.loadProfiles(
        from: userDefaults,
        credentialStore: resolvedCredentialStore
      )
      loadedProfiles = result.profiles
      pendingMigrations = result.pendingMigrationIDs
      failedLoads = result.failedLoadIDs
    }
    self.pendingCredentialMigrationIDs = pendingMigrations
    self.failedCredentialLoadIDs = failedLoads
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
    self.reclaimCriteria = Self.loadReclaimCriteria(from: userDefaults)
    self.watchFolderSettings = Self.loadWatchFolderSettings(from: userDefaults)
    self.notificationSettings = Self.loadNotificationSettings(from: userDefaults)
    self.pushNotificationSettings = Self.loadPushNotificationSettings(from: userDefaults)
    self.trackerQuotaAlertPolicy = Self.loadTrackerQuotaAlertPolicy(from: userDefaults)
    self.transferHistory = self.transferHistoryStore.history(for: resolvedProfileID)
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
    self.activeServerTelemetry = FleetServerTelemetry.connecting(
      for: activeProfile,
      isSelected: true
    )
    self.fleetConnectionCounts = FleetConnectionCounts(
      connectedServerCount: 0,
      totalServerCount: loadedProfiles.count,
      monitoredServerCount: loadedProfiles.filter {
        $0.id == resolvedProfileID || $0.fleetMonitoringEnabled
      }.count
    )
    self.client = TorrentBackendFactory.makeBackend(profile: activeProfile, transport: transport)

    if !pendingMigrations.isEmpty {
      showNotice(
        L10n.string(
          "Could not migrate RPC password to Keychain; preserving legacy credential until "
            + "Keychain is accessible."
        ),
        style: .error
      )
    } else if !failedLoads.isEmpty {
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
      && widgetSnapshotStore == nil
      && widgetCenterReloader is NoopWidgetCenterReloader
      && pollingTask == nil
      && backgroundUpdateCheckTask == nil
      && !isUsingInAppUpdater
  }

  private func makeBackend(for profile: ServerProfile) -> any TorrentBackend {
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
      let epoch = connectionEpoch
      Task { [weak self] in
        guard let self else { return }
        guard await self.syncClientProfileIfNeeded(for: epoch) else { return }
        guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
        if !isOnboardingPresented {
          startPolling()
        }
        await checkLocalDaemonStatus()
        await refreshNotificationAuthorizationState()
      }
    } else {
      if !isOnboardingPresented {
        startPolling()
      }
      Task { [weak self] in
        await self?.checkLocalDaemonStatus()
        await self?.refreshNotificationAuthorizationState()
      }
    }
  }

  // MARK: - Computed Properties

  func syncAppearance() {
    appearanceApplier.apply(appearanceMode)
  }

  func syncLanguage(syncAppleLanguages: Bool = false) {
    languageApplier.apply(languageMode, syncAppleLanguages: syncAppleLanguages)
  }

  var selectedProfile: ServerProfile {
    profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first ?? .defaultLocal
  }

  func isActionInFlight(for torrentID: TorrentID) -> Bool {
    pendingActionTorrentIDs.contains(torrentID)
  }

  func torrent(withID id: TorrentID) -> Torrent? {
    _ = torrents
    return torrentsByID[id]
  }

  func torrent(withID id: TorrentID, transmissionID: Int?) -> Torrent? {
    guard let indexed = torrent(withID: id) else { return nil }
    if indexed.transmissionID == transmissionID { return indexed }
    // Distinct Transmission entries can share the same hash-based ID.
    return torrents.first { $0.id == id && $0.transmissionID == transmissionID }
  }

  /// Non-observing lookup backed by `torrentsByID` and the untracked copy-on-write snapshot.
  func torrentSnapshot(withID id: TorrentID, transmissionID: Int?) -> Torrent? {
    guard let indexed = torrentsByID[id] else { return nil }
    if indexed.transmissionID == transmissionID { return indexed }
    // Distinct Transmission entries can share the same hash-based ID.
    return untrackedTorrents.first { $0.id == id && $0.transmissionID == transmissionID }
  }

  var isLiveSortOrderFrozen: Bool {
    sortOption.isLiveVolatile && (isTorrentListHovered || isTorrentContextMenuOpen)
  }

  func setTorrentListHovered(_ hovering: Bool) {
    guard isTorrentListHovered != hovering else { return }
    isTorrentListHovered = hovering
    updateFrozenSortOrder(forceRecompute: false)
  }

  func setTorrentContextMenuOpen(_ open: Bool) {
    guard isTorrentContextMenuOpen != open else { return }
    isTorrentContextMenuOpen = open
    updateFrozenSortOrder(forceRecompute: false)
  }

  private func updateFrozenSortOrder(forceRecompute: Bool) {
    if isLiveSortOrderFrozen {
      if forceRecompute || frozenTorrentOrderKeys == nil {
        if !forceRecompute, let cached = cachedFilteredTorrents {
          frozenTorrentOrderKeys = cached.map(FrozenTorrentRowKey.init)
        } else {
          frozenTorrentOrderKeys = computeSortedFilteredTorrents().map(FrozenTorrentRowKey.init)
        }
      }
    } else if frozenTorrentOrderKeys != nil {
      frozenTorrentOrderKeys = nil
      invalidateFilteredTorrentsCache()
    }
  }

  func prepareCardContextMenu(for torrentID: TorrentID) {
    setTorrentContextMenuOpen(true)
    contextMenuHighlightedTorrentID = torrentID
    if !selectedTorrentIDs.contains(torrentID) {
      selectSingleTorrent(torrentID)
    }
  }

  func endCardContextMenu() {
    contextMenuHighlightedTorrentID = nil
    setTorrentContextMenuOpen(false)
  }

  func requestSearchFieldFocus() {
    guard !isAnyModalSheetPresented else { return }
    searchFocusRequestID += 1
  }

  @discardableResult
  func dismissSearchField() -> Bool {
    guard isSearchFieldFocused || !searchQuery.isEmpty else { return false }
    searchQuery = ""
    isSearchFieldFocused = false
    searchDismissGeneration += 1
    return true
  }

  @discardableResult
  func toggleInspectorForSelection() -> Bool {
    guard !isAnyModalSheetPresented, !selectedTorrents.isEmpty else { return false }
    isInspectorPresented.toggle()
    return true
  }

  func toggleTrackerFilter(_ host: String) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(host)
    guard !normalized.isEmpty else { return }
    if case .tracker(let activeHost) = sidebarFilter,
      activeHost.caseInsensitiveCompare(normalized) == .orderedSame
    {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .tracker(normalized)
    }
  }

  func toggleLabelFilter(_ label: String) {
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label), !normalized.isEmpty
    else {
      return
    }
    if case .label(let activeLabel) = sidebarFilter,
      activeLabel.caseInsensitiveCompare(normalized) == .orderedSame
    {
      sidebarFilter = .status(.all)
    } else {
      sidebarFilter = .label(normalized)
    }
  }

  func updateProfilePaths(
    id: UUID,
    downloadDirPresets: [String],
    remotePathMappings: [RemotePathMapping]
  ) {
    guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
    profiles[index].downloadDirPresets = downloadDirPresets
    profiles[index].remotePathMappings = remotePathMappings
    persistProfiles()
  }

  var filteredTorrents: [Torrent] {
    _ = torrents
    _ = sidebarFilter
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    let isFrozen = isLiveSortOrderFrozen
    if let cached = cachedFilteredTorrents {
      return cached
    }
    if isFrozen, let frozenKeys = frozenTorrentOrderKeys {
      return computeFrozenFilteredTorrents(using: frozenKeys)
    }
    return computeSortedFilteredTorrents()
  }

  private func computeFrozenFilteredTorrents(
    using frozenKeys: [FrozenTorrentRowKey]
  ) -> [Torrent] {
    let filtered = computeFilteredTorrents()
    var firstIndexByKey: [FrozenTorrentRowKey: Int] = [:]
    firstIndexByKey.reserveCapacity(filtered.count)
    var overflowIndicesByKey: [FrozenTorrentRowKey: [Int]] = [:]
    for (index, torrent) in filtered.enumerated() {
      let key = FrozenTorrentRowKey(torrent)
      if firstIndexByKey[key] == nil {
        firstIndexByKey[key] = index
      } else {
        overflowIndicesByKey[key, default: []].append(index)
      }
    }

    var overflowOffsets: [FrozenTorrentRowKey: Int] = [:]
    var ordered: [Torrent] = []
    ordered.reserveCapacity(filtered.count)
    var consumed = [Bool](repeating: false, count: filtered.count)

    for key in frozenKeys {
      if let firstIndex = firstIndexByKey.removeValue(forKey: key) {
        consumed[firstIndex] = true
        ordered.append(filtered[firstIndex])
      } else if let overflow = overflowIndicesByKey[key] {
        let offset = overflowOffsets[key, default: 0]
        if offset < overflow.count {
          let index = overflow[offset]
          overflowOffsets[key] = offset + 1
          consumed[index] = true
          ordered.append(filtered[index])
        }
      }
    }

    var newlyMatching: [Torrent] = []
    for (index, torrent) in filtered.enumerated() where !consumed[index] {
      newlyMatching.append(torrent)
    }
    if !newlyMatching.isEmpty {
      let comparator = TorrentSortComparator(
        column: sortOption,
        order: sortAscending ? .forward : .reverse
      )
      newlyMatching.sort { lhs, rhs in
        let result = comparator.compare(lhs, rhs)
        if result != .orderedSame {
          return result == .orderedAscending
        }
        if lhs.transmissionID == rhs.transmissionID {
          return false
        }
        guard let lhsTxID = lhs.transmissionID else { return true }
        guard let rhsTxID = rhs.transmissionID else { return false }
        return lhsTxID < rhsTxID
      }
      ordered.append(contentsOf: newlyMatching)
    }
    cachedFilteredTorrents = ordered
    cachedFilteredTorrentIDSet = Set(ordered.map(\.id))
    filteredTorrentsRecomputeCountForTesting += 1
    return ordered
  }

  private func matchesSidebarFilter(_ torrent: Torrent) -> Bool {
    switch sidebarFilter {
    case .status(.hitAndRun):
      return hitAndRunEvaluation(for: torrent).isProtected
    case .status(let filter):
      return filter.matches(torrent, policy: hitAndRunPolicy)
    case .tracker(let host):
      return torrent.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
    case .label(let label):
      return torrent.hasLabel(label)
    }
  }

  private func computeFilteredTorrents() -> [Torrent] {
    let currentLocaleID = L10n.currentLocale
    let locale = Locale(identifier: currentLocaleID)
    let preparedQuery = TorrentSearchIndex.prepareQuery(searchQuery, locale: locale)
    if !preparedQuery.isEmpty {
      torrentSearchIndex.ensureBuilt(
        torrents: torrents,
        localeIdentifier: currentLocaleID
      )
    }

    return torrents.filter { torrent in
      guard matchesSidebarFilter(torrent) else { return false }
      guard !preparedQuery.isEmpty else { return true }
      return torrentSearchIndex.matches(torrent: torrent, preparedQuery: preparedQuery)
    }
  }

  private func computeSortedFilteredTorrents() -> [Torrent] {
    let comparator = TorrentSortComparator(
      column: sortOption,
      order: sortAscending ? .forward : .reverse
    )
    let sorted = computeFilteredTorrents().sorted(using: comparator)
    cachedFilteredTorrents = sorted
    cachedFilteredTorrentIDSet = Set(sorted.map(\.id))
    filteredTorrentsRecomputeCountForTesting += 1
    return sorted
  }

  private func filteredTorrentIDSet(
    using precomputedFiltered: [Torrent]? = nil
  ) -> Set<TorrentID> {
    if let cached = cachedFilteredTorrentIDSet {
      return cached
    }
    let visible = precomputedFiltered ?? filteredTorrents
    if let cached = cachedFilteredTorrentIDSet {
      return cached
    }
    return Set(visible.map(\.id))
  }

  var visibleFilteredTorrentIDs: Set<TorrentID> {
    _ = torrents
    _ = sidebarFilter
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    _ = isLiveSortOrderFrozen
    return filteredTorrentIDSet()
  }

  var selectedTorrents: [Torrent] {
    _ = selectedTorrentIDs
    guard !selectedTorrentIDs.isEmpty else { return [] }
    _ = torrents
    _ = sidebarFilter
    _ = searchQuery
    _ = sortOption
    _ = sortAscending
    _ = hitAndRunPolicy
    _ = isLiveSortOrderFrozen
    if let cached = cachedSelectedTorrents {
      return cached
    }
    let filtered = filteredTorrents
    if selectedTorrentIDs.count == 1, let singleID = selectedTorrentIDs.first {
      if filteredTorrentIDSet(using: filtered).contains(singleID),
        let match = torrentsByID[singleID]
      {
        let result = [match]
        cachedSelectedTorrents = result
        return result
      }
      cachedSelectedTorrents = []
      return []
    }
    let result = filtered.filter { selectedTorrentIDs.contains($0.id) }
    cachedSelectedTorrents = result
    return result
  }

  /// Cached single-pass label membership index for the currently selected visible torrents.
  ///
  /// Tracks only `selectedLabelsRevision` when `cachedSelectedTorrents` is warm or the index is
  /// cached, so speed-only delta ticks do not rebuild it or invalidate label-menu observers.
  var selectedTorrentsLabelIndex: BatchLabelIndex {
    _ = selectedLabelsRevision
    if let cached = cachedSelectedLabelIndex {
      return cached
    }
    let targets = cachedSelectedTorrents ?? selectedTorrents
    let index = BatchLabelIndex(targets: targets)
    cachedSelectedLabelIndex = index
    return index
  }

  var selectedTorrent: Torrent? {
    let visible = selectedTorrents
    let base = visible.count == 1 ? visible.first : nil
    guard let base else { return nil }
    let identityKey = base.stableIdentityKey
    let hasCachedFiles =
      selectedTorrentFilesID == base.id
      && selectedTorrentFilesIdentityKey == identityKey
      && !selectedTorrentFiles.isEmpty
    let hasCachedPeers =
      selectedTorrentPeersIdentityKey == identityKey
      && !selectedTorrentPeers.isEmpty
    let resolvedFiles = hasCachedFiles && base.files.isEmpty ? selectedTorrentFiles : base.files
    let resolvedFileStats =
      hasCachedFiles && base.fileStats.isEmpty ? selectedTorrentFileStats : base.fileStats
    let resolvedPeers = hasCachedPeers && base.peers.isEmpty ? selectedTorrentPeers : base.peers
    if hasCachedFiles || (hasCachedPeers && base.peers.isEmpty) {
      return base.withInspectorDetails(
        files: resolvedFiles,
        fileStats: resolvedFileStats,
        peers: resolvedPeers
      )
    }
    return base
  }

  func cachedPieceMap(for torrent: Torrent) -> TorrentPieceMap? {
    guard let selectedTorrentPieceMap,
      selectedTorrentPieceMap.torrentID == torrent.id,
      selectedTorrentPieceMapIdentityKey == torrent.stableIdentityKey
    else {
      return nil
    }
    return selectedTorrentPieceMap
  }

  var isAnyModalSheetPresented: Bool {
    isOnboardingPresented
      || isAddTorrentSheetPresented
      || pendingRemoval != nil
      || pendingPauseConfirmation != nil
      || isLabelEditorPresented
      || isMoveDataSheetPresented
      || isDiskReclaimerPresented
      || isCreateTorrentSheetPresented
      || isRSSManagerPresented
      || trackerEditorRequest != nil
      || isBatchTrackerReplaceSheetPresented
      || isUpdateSheetPresented
      || isKeyboardShortcutsPresented
      || feedbackSheetKind != nil
      || isQuickSwitcherPresented
  }

  var moveDataTargetTorrents: [Torrent] {
    guard !moveDataTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { moveDataTargetIDs.contains($0.id) }
    if visible.count == moveDataTargetIDs.count {
      return visible
    }
    return torrents.filter { moveDataTargetIDs.contains($0.id) }
  }

  var batchTrackerReplaceTargetTorrents: [Torrent] {
    guard !batchTrackerReplaceTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { batchTrackerReplaceTargetIDs.contains($0.id) }
    if visible.count == batchTrackerReplaceTargetIDs.count {
      return visible
    }
    return torrents.filter { batchTrackerReplaceTargetIDs.contains($0.id) }
  }

  var isTurtleModeEnabled: Bool {
    sessionConfig?.altSpeedEnabled ?? false
  }

  var labelEditorTargetTorrents: [Torrent] {
    guard !labelEditorTargetIDs.isEmpty else { return [] }
    let visible = filteredTorrents.filter { labelEditorTargetIDs.contains($0.id) }
    if visible.count == labelEditorTargetIDs.count {
      return visible
    }
    return torrents.filter { labelEditorTargetIDs.contains($0.id) }
  }

  var supportsLabels: Bool {
    sessionConfig?.supportsLabels ?? true
  }

  var supportsLabelsOnAdd: Bool {
    sessionConfig?.supportsLabelsOnAdd ?? true
  }

  var supportsTrackerList: Bool {
    sessionConfig?.supportsTrackerList ?? false
  }

  var supportsLocationChangeWithoutMove: Bool {
    selectedProfile.engine.capabilities.supportsLocationChangeWithoutMove
  }

  func bumpRefreshGenerationForTesting() {
    refreshGeneration += 1
  }

  func labelMembership(_ label: String, in targets: [Torrent]) -> BatchLabelMembership {
    guard !targets.isEmpty else { return .none }
    let matchCount = targets.reduce(0) { $0 + ($1.hasLabel(label) ? 1 : 0) }
    if matchCount == 0 { return .none }
    if matchCount == targets.count { return .all }
    return .partial
  }

  func priorityMembership(
    _ priority: TorrentBandwidthPriority,
    in targets: [Torrent]
  ) -> BatchLabelMembership {
    guard !targets.isEmpty else { return .none }
    let matchCount = targets.reduce(0) { $0 + ($1.bandwidthPriority == priority ? 1 : 0) }
    if matchCount == 0 { return .none }
    if matchCount == targets.count { return .all }
    return .partial
  }

  func selectSingleTorrent(_ id: TorrentID) {
    selectedTorrentIDs = [id]
    selectionAnchorID = id
    selectionFocusID = id
  }

  func updateTableSelection(_ newSelection: Set<TorrentID>) {
    let previousSelection = selectedTorrentIDs
    selectedTorrentIDs = newSelection

    guard !newSelection.isEmpty else {
      selectionAnchorID = nil
      selectionFocusID = nil
      return
    }

    if newSelection.count == 1, let singleID = newSelection.first {
      selectionAnchorID = singleID
      selectionFocusID = singleID
      return
    }

    let orderedIDs = filteredTorrents.map(\.id)
    let addedIDs = newSelection.subtracting(previousSelection)
    if addedIDs.count == 1, let addedID = addedIDs.first {
      if let anchor = selectionAnchorID, newSelection.contains(anchor) {
        selectionFocusID = addedID
      } else {
        selectionAnchorID = addedID
        selectionFocusID = addedID
      }
      return
    }

    if !addedIDs.isEmpty,
      let anchor = selectionAnchorID,
      newSelection.contains(anchor)
    {
      var anchorIndex: Int?
      var minAddedIndex: Int?
      var maxAddedIndex: Int?
      for (index, id) in orderedIDs.enumerated() {
        if id == anchor {
          anchorIndex = index
        }
        if addedIDs.contains(id) {
          if minAddedIndex == nil {
            minAddedIndex = index
          }
          maxAddedIndex = index
        }
      }
      if let anchorIndex, let minAddedIndex, let maxAddedIndex {
        let distMin = abs(minAddedIndex - anchorIndex)
        let distMax = abs(maxAddedIndex - anchorIndex)
        let farthestIndex = distMax > distMin ? maxAddedIndex : minAddedIndex
        selectionFocusID = orderedIDs[farthestIndex]
        return
      }
    }

    if let anchor = selectionAnchorID, !newSelection.contains(anchor) {
      selectionAnchorID =
        orderedIDs.first(where: { newSelection.contains($0) }) ?? newSelection.first
    } else if selectionAnchorID == nil {
      selectionAnchorID =
        orderedIDs.first(where: { newSelection.contains($0) }) ?? newSelection.first
    }

    if let focus = selectionFocusID, !newSelection.contains(focus) {
      selectionFocusID =
        orderedIDs.last(where: { newSelection.contains($0) }) ?? newSelection.first
    } else if selectionFocusID == nil {
      selectionFocusID =
        orderedIDs.last(where: { newSelection.contains($0) }) ?? newSelection.first
    }
  }

  func handleTorrentSelectionClick(
    torrentID: TorrentID,
    isCommandPressed: Bool,
    isShiftPressed: Bool
  ) {
    let orderedIDs = filteredTorrents.map(\.id)
    if isShiftPressed,
      let anchorID = selectionAnchorID,
      let anchorIndex = orderedIDs.firstIndex(of: anchorID),
      let clickedIndex = orderedIDs.firstIndex(of: torrentID)
    {
      let lower = min(anchorIndex, clickedIndex)
      let upper = max(anchorIndex, clickedIndex)
      let rangeIDs = Set(orderedIDs[lower...upper])
      if isCommandPressed {
        selectedTorrentIDs.formUnion(rangeIDs)
      } else {
        selectedTorrentIDs = rangeIDs
      }
      selectionFocusID = torrentID
      return
    }

    if isCommandPressed {
      if selectedTorrentIDs.contains(torrentID) {
        selectedTorrentIDs.remove(torrentID)
        if selectionAnchorID == torrentID {
          selectionAnchorID = orderedIDs.first { selectedTorrentIDs.contains($0) }
        }
        if selectionFocusID == torrentID {
          selectionFocusID = orderedIDs.first { selectedTorrentIDs.contains($0) }
        }
      } else {
        selectedTorrentIDs.insert(torrentID)
        selectionAnchorID = torrentID
        selectionFocusID = torrentID
      }
      return
    }

    selectedTorrentIDs = [torrentID]
    selectionAnchorID = torrentID
    selectionFocusID = torrentID
  }

  func selectAllFilteredTorrents() {
    let orderedIDs = filteredTorrents.map(\.id)
    selectedTorrentIDs = Set(orderedIDs)
    if let anchor = selectionAnchorID, selectedTorrentIDs.contains(anchor) {
      if selectionFocusID == nil || !(selectionFocusID.map(selectedTorrentIDs.contains) ?? false) {
        selectionFocusID = orderedIDs.last
      }
      return
    }
    selectionAnchorID = orderedIDs.first
    selectionFocusID = orderedIDs.last
  }

  func clearSelection() {
    selectedTorrentIDs = []
    selectionAnchorID = nil
    selectionFocusID = nil
    setKeyboardScrollTarget(nil)
  }

  private func setKeyboardScrollTarget(_ torrentID: TorrentID?) {
    guard let torrentID else {
      keyboardScrollRequest = nil
      return
    }
    keyboardScrollToken &+= 1
    keyboardScrollRequest = KeyboardScrollRequest(
      torrentID: torrentID,
      token: keyboardScrollToken
    )
  }

  @discardableResult
  func moveSelection(
    _ direction: SelectionMoveDirection,
    extendSelection: Bool = false
  ) -> TorrentID? {
    let orderedIDs = filteredTorrents.map(\.id)
    guard !orderedIDs.isEmpty else { return nil }

    if selectedTorrents.isEmpty {
      guard let targetID = (direction == .down ? orderedIDs.first : orderedIDs.last) else {
        return nil
      }
      selectedTorrentIDs = [targetID]
      selectionAnchorID = targetID
      selectionFocusID = targetID
      setKeyboardScrollTarget(targetID)
      return targetID
    }

    let currentIndex: Int
    if let focusID = selectionFocusID, let idx = orderedIDs.firstIndex(of: focusID) {
      currentIndex = idx
    } else if let anchorID = selectionAnchorID, let idx = orderedIDs.firstIndex(of: anchorID) {
      currentIndex = idx
    } else if direction == .down,
      let idx = orderedIDs.firstIndex(where: { selectedTorrentIDs.contains($0) })
    {
      currentIndex = idx
    } else if let idx = orderedIDs.lastIndex(where: { selectedTorrentIDs.contains($0) }) {
      currentIndex = idx
    } else {
      currentIndex = 0
    }

    let delta = direction == .down ? 1 : -1
    let nextIndex = min(max(0, currentIndex + delta), orderedIDs.count - 1)
    let targetID = orderedIDs[nextIndex]

    if extendSelection {
      let anchorID: TorrentID
      if let existingAnchor = selectionAnchorID, orderedIDs.contains(existingAnchor) {
        anchorID = existingAnchor
      } else {
        anchorID = orderedIDs[currentIndex]
      }
      let anchorIndex = orderedIDs.firstIndex(of: anchorID) ?? currentIndex
      let lower = min(anchorIndex, nextIndex)
      let upper = max(anchorIndex, nextIndex)
      selectedTorrentIDs = Set(orderedIDs[lower...upper])
      selectionAnchorID = anchorID
      selectionFocusID = targetID
    } else {
      selectedTorrentIDs = [targetID]
      selectionAnchorID = targetID
      selectionFocusID = targetID
    }

    setKeyboardScrollTarget(targetID)
    return targetID
  }

  func contextMenuTargetTorrents(for torrent: Torrent) -> [Torrent] {
    if selectedTorrentIDs.contains(torrent.id), selectedTorrents.count > 1 {
      return selectedTorrents
    }
    return [torrent]
  }

  func contextMenuTargets(forSelectionIDs ids: Set<TorrentID>) -> [Torrent] {
    guard !ids.isEmpty else { return [] }
    if ids.count == 1,
      let singleID = ids.first,
      selectedTorrentIDs.contains(singleID),
      selectedTorrents.count > 1
    {
      return selectedTorrents
    }
    return filteredTorrents.filter { ids.contains($0.id) }
  }

  func resetTableColumnCustomization() {
    tableColumnCustomization = TableColumnCustomization<Torrent>()
    userDefaults.removeObject(forKey: Keys.tableColumnCustomization)
  }

  func registerMainWindowOpener(_ opener: @escaping @MainActor () -> Void) {
    mainWindowOpener = opener
  }

  func requestMainWindowFocus() {
    mainWindowOpener?()
    if SystemNotificationDeliverer.isRunningInAppBundle, !isAppActive {
      NSApp?.activate(ignoringOtherApps: true)
    }
  }

  func setMainWindowOpen(_ isOpen: Bool) {
    if isOpen {
      guard !isMainWindowOpen else { return }
      isMainWindowOpen = true
      flushPendingMainWindowSheetIfNeeded()
    } else {
      guard isMainWindowOpen else { return }
      isMainWindowOpen = false
      resetModalSheetPresentationState()
    }
  }

  func handleModalSheetDismissed() {
    flushPendingMainWindowSheetIfNeeded()
  }

  private func resetModalSheetPresentationState() {
    isOnboardingPresented = false
    isAddTorrentSheetPresented = false
    pendingTorrentFileURL = nil
    pendingMagnetURL = nil
    pendingAddTorrentPrefill = nil
    pendingTorrentFromWatchFolder = false
    isLabelEditorPresented = false
    labelEditorTargetIDs = []
    isMoveDataSheetPresented = false
    moveDataTargetIDs = []
    isDiskReclaimerPresented = false
    isCreateTorrentSheetPresented = false
    isRSSManagerPresented = false
    trackerEditorRequest = nil
    isBatchTrackerReplaceSheetPresented = false
    batchTrackerReplaceTargetIDs = []
    isUpdateSheetPresented = false
    isKeyboardShortcutsPresented = false
    feedbackSheetKind = nil
    pendingRemoval = nil
    pendingPauseConfirmation = nil
    isQuickSwitcherPresented = false
  }

  private func flushPendingMainWindowSheetIfNeeded() {
    guard isMainWindowOpen, !isAnyModalSheetPresented else { return }
    if let pending = pendingMainWindowSheet {
      pendingMainWindowSheet = nil
      presentDeferredSheet(pending)
      return
    }
    presentNextQueuedAddTorrentIfNeeded()
  }

  private func presentDeferredSheet(_ sheet: PendingMainWindowSheet) {
    switch sheet {
    case .addTorrent:
      openAddTorrentSheet()
    case .onboarding:
      openOnboardingWizard()
    case .updateCheck:
      presentAvailableUpdateSheet()
    case .keyboardShortcuts:
      openKeyboardShortcutsSheet()
    case .feedback(let kind):
      openFeedbackSheet(kind: kind)
    case .labelEditor(let targetIDs):
      guard ensureLabelsSupported(), !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      labelEditorTargetIDs = targetIDs
      isLabelEditorPresented = true
    case .moveData(let targetIDs):
      guard !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      moveDataTargetIDs = targetIDs
      isMoveDataSheetPresented = true
    case .diskReclaimer:
      openDiskReclaimerSheet()
    case .createTorrent:
      openCreateTorrentSheet()
    case .rssManager:
      openRSSManagerSheet()
    case .trackerEditor(let request):
      guard isTrackerEditorRequestValid(request) else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      trackerEditorRequest = request
    case .batchTrackerReplace(let targetIDs):
      guard !targetIDs.isEmpty else {
        presentNextQueuedAddTorrentIfNeeded()
        return
      }
      batchTrackerReplaceTargetIDs = targetIDs
      isBatchTrackerReplaceSheetPresented = true
    case .removal(let request):
      pendingRemoval = request
    case .pauseConfirmation(let confirmation):
      pendingPauseConfirmation = confirmation
    case .quickSwitcher:
      openQuickSwitcher()
    }
  }

  func openQuickSwitcher() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .quickSwitcher
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isQuickSwitcherPresented else { return }
    isQuickSwitcherPresented = true
    requestMainWindowFocus()
  }

  func toggleQuickSwitcher() {
    if isQuickSwitcherPresented {
      isQuickSwitcherPresented = false
    } else {
      openQuickSwitcher()
    }
  }

  func openLabelEditor(for targets: [Torrent]) {
    guard ensureLabelsSupported(), !targets.isEmpty else { return }
    let targetIDs = Set(targets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .labelEditor(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isLabelEditorPresented else { return }
    labelEditorTargetIDs = targetIDs
    isLabelEditorPresented = true
    requestMainWindowFocus()
  }

  func openMoveDataSheet(for targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let targetIDs = Set(uniqueTargets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .moveData(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isMoveDataSheetPresented else { return }
    moveDataTargetIDs = targetIDs
    isMoveDataSheetPresented = true
    requestMainWindowFocus()
  }

  func openDiskReclaimerSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .diskReclaimer
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isDiskReclaimerPresented else { return }
    isDiskReclaimerPresented = true
    requestMainWindowFocus()
  }

  func openCreateTorrentSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .createTorrent
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isCreateTorrentSheetPresented else { return }
    isCreateTorrentSheetPresented = true
    requestMainWindowFocus()
  }

  func openRSSManagerSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .rssManager
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isRSSManagerPresented else { return }
    isRSSManagerPresented = true
    requestMainWindowFocus()
  }

  func currentReclaimReportRequestKey(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReportRequestKey {
    let effectiveCriteria = criteria ?? reclaimCriteria
    let effectiveNow: Date
    if let now {
      effectiveNow = now
    } else {
      _ = relativeDateReferenceMinute
      effectiveNow = Self.quantizedMinuteDate(nowProvider())
    }
    return ReclaimReportRequestKey(
      profileID: selectedProfileID,
      connectionEpoch: connectionEpoch,
      payloadGroupingRevision: payloadGroupingRevision,
      reclaimInputsRevision: reclaimInputsRevision,
      criteria: effectiveCriteria,
      hitAndRunPolicy: hitAndRunPolicy,
      referenceNow: effectiveNow
    )
  }

  func cachedReclaimReportIfFresh(for key: ReclaimReportRequestKey) -> ReclaimReport? {
    if let cached = cachedReclaimReport, cached.key == key {
      return cached.report
    }
    return nil
  }

  func cachedReclaimReportIfFresh(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReport? {
    cachedReclaimReportIfFresh(for: currentReclaimReportRequestKey(criteria: criteria, now: now))
  }

  private func cancelActiveReclaimReportBuild() {
    guard let existing = activeReclaimBuild else { return }
    activeReclaimBuild = nil
    existing.task.cancel()
    reclaimReportCancelCountForTesting += 1
  }

  private func reusablePayloadGroups(
    for key: ReclaimReportRequestKey
  ) -> [TorrentID: TorrentID]? {
    guard let cached = cachedPayloadGroups,
      cached.profileID == key.profileID,
      cached.connectionEpoch == key.connectionEpoch,
      cached.revision == key.payloadGroupingRevision
    else {
      return nil
    }
    return cached.groupsByTorrentID
  }

  // Grouping belongs to the payload revision. Report-only changes can supersede the
  // evaluation while its replacement still needs the same in-flight grouping.
  private func sharedPayloadGrouping() -> PayloadGroupingTask {
    if let activePayloadGrouping { return activePayloadGrouping }
    let snapshot = torrents
    let hook = payloadGroupingHookForTesting
    let task = PayloadGroupingTask.detached(priority: .userInitiated) {
      await hook?()
      return try? PayloadCollisionDetector.payloadGroups(
        for: snapshot,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    activePayloadGrouping = task
    return task
  }

  func loadReclaimReport(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) async -> ReclaimReport? {
    let usesLiveClock = (now == nil)
    let requestKey = currentReclaimReportRequestKey(criteria: criteria, now: now)
    if usesLiveClock, relativeDateReferenceMinute != requestKey.referenceNow {
      // Keep observable minute key in sync if clock rolled over between view body and task start.
      relativeDateReferenceMinute = requestKey.referenceNow
    }
    if let cached = cachedReclaimReport, cached.key == requestKey {
      return cached.report
    }

    let buildToken: UInt64
    let buildTask: Task<ReclaimBuildOutput, Never>
    if let existing = activeReclaimBuild, existing.key == requestKey {
      buildToken = existing.token
      buildTask = existing.task
      reclaimReportCoalesceCountForTesting += 1
    } else {
      cancelActiveReclaimReportBuild()
      nextReclaimBuildToken &+= 1
      let newToken = nextReclaimBuildToken
      let torrentsSnapshot = torrents
      let policySnapshot = hitAndRunPolicy
      let hrEvaluationsSnapshot = hitAndRunEvaluationsByID
      let existingGroups = reusablePayloadGroups(for: requestKey)
      let testHook = reclaimReportBuildHookForTesting
      let grouping = existingGroups == nil && testHook == nil ? sharedPayloadGrouping() : nil
      let newTask = Task.detached(priority: .userInitiated) { () -> ReclaimBuildOutput in
        if let testHook {
          let report = await testHook(
            requestKey, torrentsSnapshot, policySnapshot, hrEvaluationsSnapshot, existingGroups
          )
          return ReclaimBuildOutput(
            report: Task.isCancelled ? nil : report,
            payloadGroups: existingGroups,
            didBuildPayloadGroups: false
          )
        }
        let didBuildGroups = existingGroups == nil
        let groups: [TorrentID: TorrentID]
        if let existingGroups {
          groups = existingGroups
        } else if let built = await grouping?.value {
          groups = built
        } else {
          return ReclaimBuildOutput(report: nil, payloadGroups: nil, didBuildPayloadGroups: false)
        }
        guard !Task.isCancelled else {
          return ReclaimBuildOutput(
            report: nil,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        }
        do {
          let report = try SeedingReclaimer.evaluate(
            torrents: torrentsSnapshot,
            hitAndRunPolicy: policySnapshot,
            criteria: requestKey.criteria,
            now: requestKey.referenceNow,
            hitAndRunEvaluationsByID: hrEvaluationsSnapshot,
            precomputedPayloadGroups: groups,
            checkCancellation: { try Task.checkCancellation() }
          )
          return ReclaimBuildOutput(
            report: report,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        } catch {
          return ReclaimBuildOutput(
            report: nil,
            payloadGroups: groups,
            didBuildPayloadGroups: didBuildGroups
          )
        }
      }
      activeReclaimBuild = ActiveReclaimReportBuild(
        token: newToken,
        key: requestKey,
        task: newTask
      )
      buildToken = newToken
      buildTask = newTask
    }

    let output = await buildTask.value
    let latestKey = currentReclaimReportRequestKey(
      criteria: requestKey.criteria,
      now: usesLiveClock ? nil : requestKey.referenceNow
    )

    // Preserve valid payload groups if payload inputs haven't changed even if report became stale.
    if output.didBuildPayloadGroups,
      let builtGroups = output.payloadGroups,
      latestKey.profileID == requestKey.profileID,
      latestKey.connectionEpoch == requestKey.connectionEpoch,
      latestKey.payloadGroupingRevision == requestKey.payloadGroupingRevision
    {
      activePayloadGrouping = nil
      let alreadyCached =
        cachedPayloadGroups?.profileID == requestKey.profileID
        && cachedPayloadGroups?.connectionEpoch == requestKey.connectionEpoch
        && cachedPayloadGroups?.revision == requestKey.payloadGroupingRevision
      if !alreadyCached {
        cachedPayloadGroups = CachedPayloadGroups(
          profileID: requestKey.profileID,
          connectionEpoch: requestKey.connectionEpoch,
          revision: requestKey.payloadGroupingRevision,
          groupsByTorrentID: builtGroups
        )
        payloadGroupsRebuildCountForTesting += 1
      }
    }

    if usesLiveClock,
      latestKey.referenceNow != requestKey.referenceNow,
      relativeDateReferenceMinute != latestKey.referenceNow
    {
      // Keep observable minute key in sync so views re-run even when polling is paused/offline.
      relativeDateReferenceMinute = latestKey.referenceNow
    }

    guard !Task.isCancelled, latestKey == requestKey else {
      if activeReclaimBuild?.token == buildToken, latestKey != requestKey {
        activeReclaimBuild = nil
      }
      reclaimReportStaleRejectCountForTesting += 1
      return nil
    }

    if let cached = cachedReclaimReport, cached.key == requestKey {
      if activeReclaimBuild?.token == buildToken {
        activeReclaimBuild = nil
      }
      return cached.report
    }

    guard activeReclaimBuild?.token == buildToken, let report = output.report else {
      if activeReclaimBuild?.token == buildToken {
        activeReclaimBuild = nil
      }
      reclaimReportStaleRejectCountForTesting += 1
      return nil
    }

    activeReclaimBuild = nil
    cachedReclaimReport = CachedReclaimReport(
      key: requestKey,
      report: report
    )
    reclaimReportRecomputeCountForTesting += 1
    return report
  }

  func reclaimReport(
    criteria: ReclaimCriteria? = nil,
    now: Date? = nil
  ) -> ReclaimReport {
    _ = torrents
    _ = hitAndRunPolicy
    _ = reclaimCriteria

    let requestKey = currentReclaimReportRequestKey(criteria: criteria, now: now)
    if let cached = cachedReclaimReport, cached.key == requestKey {
      return cached.report
    }

    let groups: [TorrentID: TorrentID]
    if let existingGroups = reusablePayloadGroups(for: requestKey) {
      groups = existingGroups
    } else {
      let built = PayloadCollisionDetector.payloadGroups(for: torrents)
      cachedPayloadGroups = CachedPayloadGroups(
        profileID: requestKey.profileID,
        connectionEpoch: requestKey.connectionEpoch,
        revision: requestKey.payloadGroupingRevision,
        groupsByTorrentID: built
      )
      payloadGroupsRebuildCountForTesting += 1
      groups = built
    }

    let report = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: hitAndRunPolicy,
      criteria: requestKey.criteria,
      now: requestKey.referenceNow,
      hitAndRunEvaluationsByID: hitAndRunEvaluationsByID,
      precomputedPayloadGroups: groups
    )
    cachedReclaimReport = CachedReclaimReport(
      key: requestKey,
      report: report
    )
    reclaimReportRecomputeCountForTesting += 1
    return report
  }

  func makeReclaimRemovalRequest(
    for candidateIDs: Set<TorrentID>,
    in report: ReclaimReport
  ) -> PendingRemovalRequest? {
    let orderedIDs = report.candidates.map(\.id).filter { candidateIDs.contains($0) }
    guard !orderedIDs.isEmpty else { return nil }
    let liveTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard liveTargets.count == orderedIDs.count else { return nil }
    let requiresWarning = liveTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let hasCollisions = crossSeedCollisions(for: liveTargets).hasCollisions
    let defaultDeleteLocalData: Bool
    if requiresWarning || hasCollisions {
      defaultDeleteLocalData = false
    } else {
      let selection = PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: liveTargets, allTorrents: torrents
      )
      defaultDeleteLocalData = !selection.truncatedSiblings
    }
    return PendingRemovalRequest(
      torrentIDs: liveTargets.map(\.id),
      defaultDeleteLocalData: defaultDeleteLocalData,
      reclaimConnectionEpoch: connectionEpoch
    )
  }

  /// Offloads candidate file-inspection selection from `@MainActor` when preparing a
  /// reclaim removal request, revalidating epoch and live targets before returning.
  func prepareReclaimRemovalRequest(
    for candidateIDs: Set<TorrentID>,
    in report: ReclaimReport
  ) async -> PendingRemovalRequest? {
    let orderedIDs = report.candidates.map(\.id).filter { candidateIDs.contains($0) }
    guard !orderedIDs.isEmpty else { return nil }
    let liveTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard liveTargets.count == orderedIDs.count else { return nil }
    let epoch = connectionEpoch
    let requiresWarning = liveTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let hasCollisions = crossSeedCollisions(for: liveTargets).hasCollisions
    if requiresWarning || hasCollisions {
      return PendingRemovalRequest(
        torrentIDs: liveTargets.map(\.id),
        defaultDeleteLocalData: false,
        reclaimConnectionEpoch: epoch
      )
    }
    let snapshotTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try? PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: liveTargets,
        allTorrents: snapshotTorrents,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    let selection = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    guard !Task.isCancelled, connectionEpoch == epoch, let selection else { return nil }
    let currentTargets = orderedIDs.compactMap { torrentsByID[$0] }
    guard currentTargets.count == orderedIDs.count else { return nil }
    let stillRequiresWarning = currentTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    let stillHasCollisions = crossSeedCollisions(for: currentTargets).hasCollisions
    return PendingRemovalRequest(
      torrentIDs: currentTargets.map(\.id),
      defaultDeleteLocalData: !stillRequiresWarning && !stillHasCollisions
        && !selection.truncatedSiblings,
      reclaimConnectionEpoch: epoch
    )
  }

  func liveReclaimSelection(
    _ selected: Set<TorrentID>, from key: ReclaimReportRequestKey?
  ) -> Set<TorrentID> {
    guard key?.connectionEpoch == connectionEpoch, key?.profileID == selectedProfileID else {
      return []
    }
    return selected.filter { torrentsByID[$0] != nil }
  }

  func canConfirmReclaimRemoval(_ request: PendingRemovalRequest) async -> Bool {
    guard request.reclaimConnectionEpoch == connectionEpoch,
      hasAllRemovalTargets(for: request),
      await loadReclaimReport() != nil,
      request.reclaimConnectionEpoch == connectionEpoch,
      hasAllRemovalTargets(for: request),
      let report = cachedReclaimReportIfFresh()
    else { return false }
    return Set(request.torrentIDs).isSubset(of: report.candidates.lazy.map(\.id))
  }

  func openAddTrackerEditor(for torrent: Torrent) {
    let request = TrackerEditorRequest.add(
      torrentID: torrent.id,
      torrentIdentityKey: torrent.stableIdentityKey
    )
    if !isMainWindowOpen {
      pendingMainWindowSheet = .trackerEditor(request)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || trackerEditorRequest != nil else { return }
    trackerEditorRequest = request
    requestMainWindowFocus()
  }

  func openEditTrackerEditor(for torrent: Torrent, tracker: TrackerStat) {
    let request = TrackerEditorRequest.edit(
      torrentID: torrent.id,
      torrentIdentityKey: torrent.stableIdentityKey,
      trackerID: tracker.id,
      expectedAnnounce: tracker.announce
    )
    if !isMainWindowOpen {
      pendingMainWindowSheet = .trackerEditor(request)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || trackerEditorRequest != nil else { return }
    trackerEditorRequest = request
    requestMainWindowFocus()
  }

  func openBatchTrackerReplaceSheet(for targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let targetIDs = Set(uniqueTargets.map(\.id))
    if !isMainWindowOpen {
      pendingMainWindowSheet = .batchTrackerReplace(targetIDs)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isBatchTrackerReplaceSheetPresented else { return }
    batchTrackerReplaceTargetIDs = targetIDs
    isBatchTrackerReplaceSheetPresented = true
    requestMainWindowFocus()
  }

  private func isTrackerEditorRequestValid(_ request: TrackerEditorRequest) -> Bool {
    guard
      let torrent = torrentsByID[request.torrentID],
      torrent.stableIdentityKey == request.torrentIdentityKey
    else {
      return false
    }
    switch request {
    case .add:
      return true
    case .edit(_, _, let trackerID, let expectedAnnounce):
      let expectedTrimmed = expectedAnnounce.trimmingCharacters(in: .whitespacesAndNewlines)
      return torrent.trackerStats.contains(where: {
        $0.id == trackerID
          && $0.announce.trimmingCharacters(in: .whitespacesAndNewlines) == expectedTrimmed
      })
    }
  }

  private func reconcileInspectedSelection() {
    let newSingleID = selectedTorrentID
    let newIdentityKey = newSingleID.flatMap { torrentsByID[$0]?.stableIdentityKey }
    guard newSingleID != lastInspectedTorrentID || newIdentityKey != lastInspectedTorrentIdentityKey
    else {
      return
    }
    lastInspectedTorrentID = newSingleID
    lastInspectedTorrentIdentityKey = newIdentityKey
    cancelInFlightInspectorDetailsRefresh()
    clearInspectorDetailCaches()
    syncInspectedTorrentHistorySelection()
    if isInspectorPresented, newSingleID != nil {
      scheduleSelectedTorrentInspectorDetailsRefresh()
    }
  }

  private func clearInspectorDetailCaches() {
    selectedTorrentFiles = []
    selectedTorrentFileStats = []
    selectedTorrentFilesID = nil
    selectedTorrentFilesIdentityKey = nil
    selectedTorrentPeers = []
    selectedTorrentPeersIdentityKey = nil
    selectedTorrentPieceMap = nil
    selectedTorrentPieceMapIdentityKey = nil
  }

  private func clearKeyboardScrollTargetIfHidden() {
    guard let scrollTarget = keyboardScrollTargetID else { return }
    let visibleIDs = Set(filteredTorrents.map(\.id))
    if !visibleIDs.contains(scrollTarget) {
      setKeyboardScrollTarget(nil)
    }
  }

  var totalDownloadSpeed: Int64 {
    guard connectionState.isConnected else { return 0 }
    return sessionStats?.downloadSpeed
      ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateDownload)) }
  }

  var totalUploadSpeed: Int64 {
    guard connectionState.isConnected else { return 0 }
    return sessionStats?.uploadSpeed
      ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateUpload)) }
  }

  var seedingAnalytics: SeedingAnalyticsSnapshot {
    _ = sessionStats
    _ = torrents
    _ = languageMode
    let currentLocale = L10n.currentLocale
    if let cached = cachedSeedingAnalytics, cached.locale == currentLocale {
      return cached.snapshot
    }
    let snapshot = SeedingAnalyticsBuilder.build(sessionStats: sessionStats, torrents: torrents)
    cachedSeedingAnalytics = CachedSeedingAnalytics(locale: currentLocale, snapshot: snapshot)
    seedingAnalyticsRecomputeCountForTesting += 1
    return snapshot
  }

  func focusTracker(_ host: String) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(host)
    guard !normalized.isEmpty else { return }
    sidebarFilter = .tracker(normalized)
  }

  func focusTorrentInMainWindow(_ torrentID: TorrentID) {
    guard let torrent = torrentsByID[torrentID] else { return }
    sidebarFilter = .status(.all)
    selectedTorrentIDs = [torrent.id]
    selectionAnchorID = torrent.id
    selectionFocusID = torrent.id
    setKeyboardScrollTarget(torrent.id)
  }

  func flushTransferHistory() {
    transferHistoryStore.flush()
    // flushRSSFeeds records the failure for the app before throwing.
    try? flushRSSFeeds()
  }

  func flushRSSFeeds() throws {
    completePreLoadMutationsBeforeFlush()
    let result = Result { try rssFeedStore.flush() }
    // Termination cannot yield to the queued main-actor callback. Only acknowledge an
    // actual submission, never a newer retained edit that failed validation.
    if let generation = pendingRSSWriteGeneration {
      handleRSSPersistCompletion(result, generation: generation)
    }
    try result.get()
  }

  func makeSeedingReportData(
    scope: SeedingExportScope,
    format: SeedingExportFormat
  ) throws -> Data {
    try SeedingReportExporter.exportData(
      scope: scope,
      format: format,
      snapshot: seedingAnalytics,
      torrents: torrents,
      profile: selectedProfile,
      exportedAt: nowProvider()
    )
  }

  @discardableResult
  func exportSeedingReport(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    to destinationURL: URL
  ) -> Bool {
    do {
      let data = try makeSeedingReportData(scope: scope, format: format)
      try data.write(to: destinationURL, options: [.atomic])
      showNotice(
        L10n.format("Exported seeding report to %@", destinationURL.lastPathComponent),
        style: .success
      )
      return true
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not export seeding report: %@", detail),
        style: .error
      )
      return false
    }
  }

  @discardableResult
  func exportSeedingReportAsync(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    to destinationURL: URL
  ) async -> Bool {
    let snapshot = seedingAnalytics
    let currentTorrents = torrents
    let profile = selectedProfile
    let exportedAt = nowProvider()

    do {
      try await Task.detached(priority: .userInitiated) {
        let data = try SeedingReportExporter.exportData(
          scope: scope,
          format: format,
          snapshot: snapshot,
          torrents: currentTorrents,
          profile: profile,
          exportedAt: exportedAt
        )
        try data.write(to: destinationURL, options: [.atomic])
      }.value
      showNotice(
        L10n.format("Exported seeding report to %@", destinationURL.lastPathComponent),
        style: .success
      )
      return true
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not export seeding report: %@", detail),
        style: .error
      )
      return false
    }
  }

  private func clearDisabledQuotaAlertsState() {
    if !activeQuotaAlerts.isEmpty {
      activeQuotaAlerts = []
    }
    quotaAlertsNeedsRecompute = false
    quotaAlertsDeferredByCooldown = false
    lastQuotaAlertsRecomputedAt = nil
  }

  @discardableResult
  private func recomputeQuotaAlerts(
    snapshot: SeedingAnalyticsSnapshot? = nil,
    deliverNotifications: Bool
  ) -> [AppNotificationPayload] {
    guard trackerQuotaAlertPolicy.isEnabled else {
      clearDisabledQuotaAlertsState()
      return []
    }
    let resolvedSnapshot = snapshot ?? seedingAnalytics
    let alerts = TrackerQuotaAlertEvaluator.evaluate(
      snapshot: resolvedSnapshot,
      torrents: torrents,
      policy: trackerQuotaAlertPolicy
    )
    if alerts != activeQuotaAlerts {
      activeQuotaAlerts = alerts
    }
    quotaAlertsNeedsRecompute = false
    guard deliverNotifications else { return [] }
    return notificationTracker.processQuotaAlerts(
      alerts,
      profileName: selectedProfile.name,
      settings: notificationSettings
    )
  }

  var errorCount: Int {
    filterCounts.errors
  }

  var activeCount: Int {
    filterCounts.active
  }

  var protectedTorrentCount: Int {
    filterCounts.hitAndRun
  }

  var knownTrackerHosts: [String] {
    var seen = Set<String>()
    for torrent in torrents {
      for host in torrent.allTrackerHosts where !host.isEmpty {
        seen.insert(host)
      }
    }
    for override in hitAndRunPolicy.trackerOverrides where !override.trackerHost.isEmpty {
      seen.insert(override.trackerHost)
    }
    return seen.sorted()
  }

  func hitAndRunEvaluation(for torrent: Torrent) -> HitAndRunEvaluation {
    _ = hitAndRunPolicy
    if let cached = hitAndRunEvaluationsByID[torrent.id],
      cached.secondsSeeding == max(0, torrent.secondsSeeding),
      cached.currentRatio.bitPattern == torrent.uploadRatio.bitPattern
    {
      return cached
    }
    return hitAndRunPolicy.evaluate(for: torrent)
  }

  func upsertTrackerOverride(_ override: TrackerHitAndRunOverride) {
    let normalized = TrackerHitAndRunOverride.normalizeHost(override.trackerHost)
    guard !normalized.isEmpty else { return }
    var updatedOverride = override
    updatedOverride.trackerHost = normalized

    var list = hitAndRunPolicy.trackerOverrides
    let rawInsertIndex =
      list.firstIndex(where: { $0.id == updatedOverride.id })
      ?? list.firstIndex(where: { $0.trackerHost == normalized })
      ?? list.endIndex
    let removedBeforeInsert =
      list.prefix(rawInsertIndex)
      .filter { $0.id == updatedOverride.id || $0.trackerHost == normalized }
      .count
    list.removeAll { $0.id == updatedOverride.id || $0.trackerHost == normalized }
    let targetIndex = min(max(0, rawInsertIndex - removedBeforeInsert), list.endIndex)
    list.insert(updatedOverride, at: targetIndex)
    hitAndRunPolicy.trackerOverrides = list
  }

  func removeTrackerOverride(id: UUID) {
    hitAndRunPolicy.trackerOverrides.removeAll { $0.id == id }
  }

  var isPTSafe: Bool? {
    guard connectionState.isConnected else { return nil }
    return sessionConfig?.isPTSafe
  }

  var unsafeProtocols: [String] {
    sessionConfig?.unsafeProtocols ?? []
  }

  var downloadDirPresetsForActiveServer: [String] {
    var result: [String] = []
    var seen = Set<String>()

    if let daemonDir = sessionConfig?.downloadDir, !daemonDir.isEmpty {
      if seen.insert(daemonDir).inserted {
        result.append(daemonDir)
      }
    }
    for preset in selectedProfile.downloadDirPresets {
      let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, seen.insert(trimmed).inserted {
        result.append(trimmed)
      }
    }
    return result
  }

  private struct DirectorySuggestionInputs: Equatable {
    let defaultPath: String?
    let presets: [String]
    let directories: [DiscoveredDownloadDirectory]
  }

  var downloadDirSuggestionsForActiveServer: [DownloadDirectorySuggestion] {
    // Read all observable inputs even on cache hits so an open picker stays subscribed.
    let inputs = DirectorySuggestionInputs(
      defaultPath: sessionConfig?.downloadDir,
      presets: selectedProfile.downloadDirPresets,
      directories: discoveredDownloadDirs
    )
    if let cachedDirectorySuggestions, cachedDirectorySuggestions.inputs == inputs {
      return cachedDirectorySuggestions.values
    }
    directorySuggestionsRecomputeCountForTesting += 1
    let suggestions = DownloadDirectoryCatalog.buildSuggestions(
      sessionDownloadDir: inputs.defaultPath,
      savedPresets: inputs.presets,
      discovered: inputs.directories
    )
    cachedDirectorySuggestions = (inputs, suggestions)
    return suggestions
  }

  func isSavedDownloadDirPreset(_ path: String) -> Bool {
    DownloadDirectoryCatalog.isSavedPresetOrDefault(
      path,
      sessionDownloadDir: sessionConfig?.downloadDir,
      savedPresets: selectedProfile.downloadDirPresets
    )
  }

  func count(for filter: TorrentFilter) -> Int {
    filterCounts.count(for: filter)
  }

  // MARK: - Polling Lifecycle

  var isUIOccluded: Bool {
    !isMenuBarPopoverVisible && (!isAppActive || isWindowOccluded)
  }

  var isPollingIdle: Bool {
    torrents.allSatisfy { torrent in
      torrent.rateDownload == 0
        && torrent.rateUpload == 0
        && torrent.status != .download
        && torrent.status != .check
    }
  }

  var effectivePollingDelay: TimeInterval {
    pollingBackoff.nextDelay(
      baseInterval: pollingInterval,
      isOccluded: isUIOccluded,
      isIdle: isPollingIdle
    )
  }

  func setMenuBarPopoverVisible(_ visible: Bool) {
    let wasOccluded = isUIOccluded
    isMenuBarPopoverVisible = visible
    if visible && wasOccluded {
      refreshNow()
    }
  }

  func startPolling(initialManualRefresh: Bool = false) {
    isPollingDesired = true
    reconcileFleetMonitor()
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    pollingTask?.cancel()
    pollingTask = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      await self.refresh(
        forceSessionFetch: true,
        forceFullSync: true,
        isManual: initialManualRefresh
      )

      while !Task.isCancelled {
        let sleepDuration = self.effectivePollingDelay
        try? await Task.sleep(nanoseconds: Self.pollingSleepNanoseconds(for: sleepDuration))
        if Task.isCancelled { break }
        if self.pausePollingInBackground && !self.isAppActive {
          continue
        }
        await self.refresh(forceSessionFetch: false, isManual: false)
      }
    }
  }

  func stopPolling() {
    isPollingDesired = false
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    profileMetadataSyncTask?.cancel()
    profileMetadataSyncTask = nil
    pollingTask?.cancel()
    pollingTask = nil
    rssPollingTask?.cancel()
    rssPollingTask = nil
    noticeDismissTask?.cancel()
    noticeDismissTask = nil
    cancelPendingWidgetSnapshotWrites()
    stopBackgroundUpdateChecks()
    transferHistoryLoadTask?.cancel()
    transferHistoryLoadTask = nil
    diskSpaceCheckTask?.cancel()
    diskSpaceCheckTask = nil
    enqueueFleetControl { monitor in
      await monitor.stopAll()
    }
    diskSpaceCheckToken = nil
    cancelActivePushDispatchTasks()
    cancelInFlightPortTest()
    cancelInFlightInspectorDetailsRefresh()
  }

  func refreshNow() {
    pollingBackoff.reset()
    if currentBackoffDelay != nil {
      currentBackoffDelay = nil
    }
    if !connectionState.isConnected {
      connectionState = .connecting
    }
    if isPollingDesired || pollingTask != nil {
      startPolling(initialManualRefresh: true)
      return
    }
    let epoch = connectionEpoch
    Task { [weak self] in
      guard let self else { return }
      await self.refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
      guard epoch == self.connectionEpoch else { return }
      if self.selectedProfile.isLocalTransmission && !self.connectionState.isConnected {
        await self.checkLocalDaemonStatus()
      }
    }
  }

  private func syncClientProfileIfNeeded(for epoch: Int) async -> Bool {
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    let targetProfile = selectedProfile
    if syncedClientProfileEpoch == epoch,
      let binding = syncedClientProfileBinding,
      binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
      binding.expectedProfileID == targetProfile.id
    {
      let activeClient = client
      let liveSnapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      if binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
        liveSnapshot.profile.id == binding.expectedProfileID,
        liveSnapshot.epoch == binding.expectedEpoch,
        !Self.connectionOrCredentialsChanged(from: liveSnapshot.profile, to: targetProfile)
      {
        return true
      }
    }

    if client.engineKind != targetProfile.engine {
      client = makeBackend(for: targetProfile)
    }
    let activeClient = client
    let backendID = UInt(bitPattern: ObjectIdentifier(activeClient))
    await activeClient.updateProfile(targetProfile)
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    var snapshot = await activeClient.profileSnapshot
    guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    if snapshot.profile != targetProfile {
      await activeClient.updateProfile(targetProfile)
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      snapshot = await activeClient.profileSnapshot
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
    }
    guard snapshot.profile.id == targetProfile.id,
      !Self.connectionOrCredentialsChanged(from: snapshot.profile, to: targetProfile)
    else {
      return false
    }
    syncedClientProfileBinding = BackendProfileBinding(
      backendID: backendID,
      expectedProfileID: snapshot.profile.id,
      expectedEpoch: snapshot.epoch
    )
    syncedClientProfileEpoch = epoch
    return true
  }

  private func withBoundClient<T: Sendable>(
    for epoch: Int,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    guard !Task.isCancelled else { throw CancellationError() }
    guard epoch == connectionEpoch,
      syncedClientProfileEpoch == epoch,
      let binding = syncedClientProfileBinding,
      binding.backendID == UInt(bitPattern: ObjectIdentifier(client)),
      binding.expectedProfileID == selectedProfile.id
    else {
      throw TransmissionRPCError.profileChanged
    }
    let activeClient = client
    return try await Self.runBound(binding: binding, client: activeClient, operation: operation)
  }

  private nonisolated static func runBound<T: Sendable>(
    binding: BackendProfileBinding,
    client: any TorrentBackend,
    operation: @Sendable (any TorrentBackend) async throws -> T
  ) async throws -> T {
    try await BackendProfileBinding.withBinding(binding) {
      try await operation(client)
    }
  }

  private func isDeltaSyncAgeExceeded(at now: Date) -> Bool {
    guard let lastSuccessfulSyncAt else { return true }
    let elapsed = now.timeIntervalSince(lastSuccessfulSyncAt)
    return elapsed > Self.maxDeltaSyncAge || elapsed < 0
  }

  private static func isCancellationError(_ error: Error) -> Bool {
    if Task.isCancelled || error is CancellationError {
      return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
  }

  private static func isCancellationOrProfileChange(_ error: Error) -> Bool {
    if isCancellationError(error) {
      return true
    }
    if case TransmissionRPCError.profileChanged = error {
      return true
    }
    return false
  }

  private static func connectionOrCredentialsChanged(
    from previous: ServerProfile?,
    to updated: ServerProfile
  ) -> Bool {
    guard let previous else { return true }
    return !previous.matchesConnection(of: updated)
      || previous.rpcURL != updated.rpcURL
      || previous.host != updated.host
      || previous.port != updated.port
      || previous.rpcPath != updated.rpcPath
      || previous.useHTTPS != updated.useHTTPS
  }

  private enum SyncFetchMode {
    case delta
    case full
  }

  private struct SyncBundle {
    let delta: TorrentDeltaResponse
    let stats: SessionStats
    let config: SessionConfig?
  }

  private struct AcceptedFullRefresh {
    let torrents: [Torrent]
    let stats: SessionStats
    let config: SessionConfig?
    let finalSessionState: BackendSessionSyncState
  }

  private enum AcceptedRefresh {
    case full(AcceptedFullRefresh)
    case delta(
      mergeResult: TorrentDeltaMergeResult,
      stats: SessionStats,
      config: SessionConfig?,
      finalSessionState: BackendSessionSyncState
    )
  }

  /// Synchronously commits an accepted full refresh after final staleness checks.
  private func applyFullRefresh(_ accepted: AcceptedFullRefresh) -> Bool {
    let resolvedFullTorrents = applyingOptimisticOverlays(to: accepted.torrents)
    hasCompletedFullTorrentSync = true
    deltaTicksSinceFullSync = 0
    let torrentsChanged = (resolvedFullTorrents != torrents)
    if torrentsChanged {
      torrents = resolvedFullTorrents
    }
    return torrentsChanged
  }

  private func fetchSyncBundle(
    from client: any TorrentBackend,
    mode: SyncFetchMode,
    fetchSession: Bool
  ) async throws -> SyncBundle {
    if client.engineKind == .qbittorrent {
      let delta: TorrentDeltaResponse
      switch mode {
      case .delta:
        delta = try await client.getRecentlyActiveTorrents()
      case .full:
        delta = try await client.getTorrentDelta(target: .all)
      }
      let config = fetchSession ? try await client.getSession() : nil
      let stats: SessionStats
      if let bundledStats = delta.sessionStats {
        stats = bundledStats
      } else {
        stats = try await client.getSessionStats()
      }
      return SyncBundle(delta: delta, stats: stats, config: config)
    }

    let delta: TorrentDeltaResponse
    let stats: SessionStats
    let config: SessionConfig?
    switch mode {
    case .delta:
      async let fetchedDelta = client.getRecentlyActiveTorrents()
      async let fetchedStats = client.getSessionStats()
      config = fetchSession ? try await client.getSession() : nil
      (delta, stats) = try await (fetchedDelta, fetchedStats)
    case .full:
      async let fetchedTorrents = client.getTorrents()
      async let fetchedStats = client.getSessionStats()
      config = fetchSession ? try await client.getSession() : nil
      let (torrents, loadedStats) = try await (fetchedTorrents, fetchedStats)
      delta = TorrentDeltaResponse(torrents: torrents, removedIDs: [])
      stats = loadedStats
    }
    return SyncBundle(delta: delta, stats: stats, config: config)
  }

  private func fetchFullResyncBundle(
    from client: any TorrentBackend
  ) async throws -> (torrents: [Torrent], stats: SessionStats, config: SessionConfig) {
    let bundle = try await fetchSyncBundle(from: client, mode: .full, fetchSession: true)
    guard let config = bundle.config else {
      throw TransmissionRPCError.decodingError("Missing session configuration in full resync.")
    }
    return (bundle.delta.torrents, bundle.stats, config)
  }

  func refresh(
    forceSessionFetch: Bool = false,
    forceFullSync: Bool = false,
    isManual: Bool = false
  ) async {
    _ = await performRefresh(
      forceSessionFetch: forceSessionFetch, forceFullSync: forceFullSync, isManual: isManual
    )
  }

  /// Only a successful, unsuperseded refresh can authorize a destructive action.
  private func performRefresh(
    forceSessionFetch: Bool, forceFullSync: Bool, isManual: Bool
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    let epoch = connectionEpoch
    lastRefreshStartedEpoch = epoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }

    refreshGeneration += 1
    let refreshGen = refreshGeneration

    if forceFullSync {
      pendingForceFullSync = true
    }
    if forceSessionFetch {
      pendingForceSessionFetch = true
    }
    let effectiveForceSessionFetch = forceSessionFetch || pendingForceSessionFetch
    let sessionGenAtStart = sessionConfigGeneration

    if isManual {
      activeManualRefreshCount += 1
      if !isRefreshing {
        isRefreshing = true
      }
    }
    defer {
      if isManual {
        activeManualRefreshCount = max(0, activeManualRefreshCount - 1)
        if activeManualRefreshCount == 0 && isRefreshing {
          isRefreshing = false
        }
      }
    }

    await beforeRefreshSessionStateForTesting?()
    let sessionStateBefore = await client.sessionSyncState
    guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
      return false
    }

    let sessionRotatedBeforeFetch =
      hasCompletedFullTorrentSync
      && lastSyncedSessionState != nil
      && sessionStateBefore != lastSyncedSessionState
    let deltaAgeExceeded =
      hasCompletedFullTorrentSync && isDeltaSyncAgeExceeded(at: nowProvider())
    // A superseded refresh can finish during the session read. Check both flags together.
    let effectiveForceFullSync = forceFullSync || pendingForceFullSync
    let isQBitClient = client.engineKind == .qbittorrent
    let mustForceFullSync =
      effectiveForceFullSync
      || sessionRotatedBeforeFetch
      || deltaAgeExceeded
      || (isQBitClient && activeQBitSyncCount > 0)
    let mustForceSessionFetch =
      effectiveForceSessionFetch || sessionRotatedBeforeFetch || deltaAgeExceeded

    let shouldUseDelta =
      hasCompletedFullTorrentSync
      && !mustForceFullSync
      && connectionState.isConnected
      && deltaTicksSinceFullSync < Self.fullResyncIntervalTicks

    // qBittorrent can advance the RID before tracker and preference requests finish.
    var awaitingQBitCommit = isQBitClient
    if isQBitClient {
      activeQBitSyncCount += 1
    }
    defer {
      if awaitingQBitCommit && epoch == connectionEpoch {
        activeQBitSyncCount -= 1
        pendingForceFullSync = true
      }
    }

    do {
      // A heartbeat renews the safety badge, so verify the daemon's settings on that poll.
      let shouldFetchSession =
        mustForceSessionFetch || sessionConfig == nil || (pollTickCount % 8 == 0)
        || shouldVerifyWidgetSession(at: nowProvider())
      let acceptedRefresh: AcceptedRefresh

      if shouldUseDelta {
        let initialBundle = try await fetchSyncBundle(
          from: client,
          mode: .delta,
          fetchSession: shouldFetchSession
        )
        let delta = initialBundle.delta
        let stats = initialBundle.stats
        let initialConfig = initialBundle.config
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }
        let sessionStateAfter = await client.sessionSyncState
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }

        let adjustedDeltaTorrents = applyingOptimisticOverlays(to: delta.torrents)
        let mergeResult = TorrentDeltaMerger.mergeWithDiff(
          current: torrents,
          updated: adjustedDeltaTorrents,
          removedIDs: delta.removedIDs,
          identityIndex: torrentDeltaIdentityIndex
        )
        let sessionRotatedDuringFetch = sessionStateAfter != sessionStateBefore
        let countMismatch = mergeResult.torrents.count != stats.torrentCount
        let needsFullResync =
          sessionRotatedDuringFetch
          || delta.hasUnresolvedIdentityChanges
          || mergeResult.hasIdentityMismatch
          || countMismatch

        if needsFullResync {
          let (fullTorrents, latestStats, latestConfig) = try await fetchFullResyncBundle(
            from: client
          )
          guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
            return false
          }
          let postResyncSessionState = await client.sessionSyncState
          acceptedRefresh = .full(
            AcceptedFullRefresh(
              torrents: fullTorrents,
              stats: latestStats,
              config: latestConfig,
              finalSessionState: postResyncSessionState
            )
          )
        } else {
          acceptedRefresh = .delta(
            mergeResult: mergeResult,
            stats: stats,
            config: initialConfig,
            finalSessionState: sessionStateAfter
          )
        }
      } else {
        let initialBundle = try await fetchSyncBundle(
          from: client,
          mode: .full,
          fetchSession: shouldFetchSession
        )
        let fullTorrents = initialBundle.delta.torrents
        let stats = initialBundle.stats
        let initialConfig = initialBundle.config
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }
        let sessionStateAfter = await client.sessionSyncState
        guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
          return false
        }

        if sessionStateBefore.sessionID != nil && sessionStateAfter != sessionStateBefore {
          let (reloadedTorrents, reloadedStats, reloadedConfig) = try await fetchFullResyncBundle(
            from: client
          )
          guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
            return false
          }
          let postResyncSessionState = await client.sessionSyncState
          acceptedRefresh = .full(
            AcceptedFullRefresh(
              torrents: reloadedTorrents,
              stats: reloadedStats,
              config: reloadedConfig,
              finalSessionState: postResyncSessionState
            )
          )
        } else {
          acceptedRefresh = .full(
            AcceptedFullRefresh(
              torrents: fullTorrents,
              stats: stats,
              config: initialConfig,
              finalSessionState: sessionStateAfter
            )
          )
        }
      }

      guard !Task.isCancelled, epoch == connectionEpoch, refreshGen == refreshGeneration else {
        return false
      }

      let newStats: SessionStats
      let fetchedConfig: SessionConfig?
      let usedDelta: Bool
      let finalSessionState: BackendSessionSyncState
      let torrentsChanged: Bool
      let deltaChangedTorrents: [Torrent]
      let deltaRemovedIDs: [TorrentID]

      switch acceptedRefresh {
      case .full(let accepted):
        usedDelta = false
        newStats = accepted.stats
        fetchedConfig = accepted.config
        finalSessionState = accepted.finalSessionState
        deltaChangedTorrents = []
        deltaRemovedIDs = []
        torrentsChanged = applyFullRefresh(accepted)
      case .delta(let mergeResult, let stats, let initialConfig, let sessionStateAfter):
        usedDelta = true
        newStats = stats
        fetchedConfig = initialConfig
        finalSessionState = sessionStateAfter
        deltaTicksSinceFullSync += 1
        torrentsChanged = mergeResult.didChange
        deltaChangedTorrents = mergeResult.changedTorrents
        deltaRemovedIDs = mergeResult.actuallyRemovedIDs
        if torrentsChanged {
          applyDeltaTorrents(
            mergeResult.torrents,
            changedTorrents: deltaChangedTorrents,
            removedIDs: deltaRemovedIDs,
            reboundIdentityIndex: mergeResult.reboundIdentityIndex
          )
        }
      }

      if !usedDelta {
        pendingForceFullSync = false
      }
      if awaitingQBitCommit {
        activeQBitSyncCount -= 1
        awaitingQBitCommit = false
      }
      if fetchedConfig != nil {
        pendingForceSessionFetch = false
      }
      lastSyncedSessionState = finalSessionState
      pollingBackoff.recordSuccess()
      if currentBackoffDelay != nil {
        currentBackoffDelay = nil
      }
      let statsChanged = (sessionStats != newStats)
      if statsChanged {
        sessionStats = newStats
      }
      var configChanged = false
      if let fetchedConfig, sessionGenAtStart == sessionConfigGeneration {
        if sessionConfig != fetchedConfig {
          sessionConfig = fetchedConfig
          configChanged = true
        } else {
          lastWidgetSessionCheckAt = nowProvider()
        }
      }
      let wasDisconnected = !connectionState.isConnected
      if wasDisconnected {
        if lastRPCErrorCategory != .none {
          lastRPCErrorCategory = .none
        }
        connectionState = .connected
      }
      let now = nowProvider()
      lastSuccessfulSyncAt = now
      let refreshWidgetImmediately = wasDisconnected || deltaAgeExceeded
      if torrentsChanged || statsChanged || configChanged || refreshWidgetImmediately {
        syncDockTile()
        publishWidgetSnapshotIfNeeded(forceImmediate: refreshWidgetImmediately)
      } else if (fetchedConfig != nil && sessionGenAtStart == sessionConfigGeneration
        && shouldPublishWidgetHeartbeat(at: now))
        || shouldFlushPendingWidgetSnapshot(at: now)
      {
        publishWidgetSnapshotIfNeeded(forceImmediate: false, markDirtyIfThrottled: false)
      }
      lastPollCompletedAt = now
      if torrentsChanged
        || statsChanged
        || wasDisconnected
        || lastUpdatedAt == nil
        || abs(now.timeIntervalSince(lastUpdatedAt ?? .distantPast)) >= 60
      {
        lastUpdatedAt = now
      }
      let quantizedMinute = Self.quantizedMinuteDate(now)
      if quantizedMinute != relativeDateReferenceMinute {
        relativeDateReferenceMinute = quantizedMinute
      }
      pollTickCount += 1
      let (lifecycleNotifications, pushEvents) = evaluateRefreshNotificationsAndPushEvents(
        usedDelta: usedDelta,
        torrentsChanged: torrentsChanged,
        deltaChangedTorrents: deltaChangedTorrents,
        deltaRemovedIDs: deltaRemovedIDs,
        now: now
      )
      let quotaNotifications = recordTransferHistoryAndQuotaAlerts(
        now: now,
        isManual: isManual,
        effectiveForceFullSync: effectiveForceFullSync,
        torrentsChanged: torrentsChanged,
        statsChanged: statsChanged
      )
      let allNotifications = lifecycleNotifications + quotaNotifications
      scheduleBackgroundRefreshProbes(now: now, epoch: epoch)

      guard !Task.isCancelled, epoch == connectionEpoch else { return false }

      if torrentsChanged {
        let existingSelected = selectedTorrentIDs.filter { torrentsByID[$0] != nil }
        if existingSelected != selectedTorrentIDs {
          selectedTorrentIDs = existingSelected
        }
        reconcileInspectedSelection()
        if let anchor = selectionAnchorID, torrentsByID[anchor] == nil {
          selectionAnchorID =
            filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
        }
        if let focus = selectionFocusID, torrentsByID[focus] == nil {
          selectionFocusID =
            filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
        }
        if let scrollTarget = keyboardScrollTargetID, torrentsByID[scrollTarget] == nil {
          setKeyboardScrollTarget(nil)
        }
        if !labelEditorTargetIDs.isEmpty {
          labelEditorTargetIDs = labelEditorTargetIDs.filter { torrentsByID[$0] != nil }
          if labelEditorTargetIDs.isEmpty {
            isLabelEditorPresented = false
          }
        }
        if !moveDataTargetIDs.isEmpty {
          moveDataTargetIDs = moveDataTargetIDs.filter { torrentsByID[$0] != nil }
          if moveDataTargetIDs.isEmpty {
            isMoveDataSheetPresented = false
          }
        }
        if !batchTrackerReplaceTargetIDs.isEmpty {
          batchTrackerReplaceTargetIDs = batchTrackerReplaceTargetIDs.filter {
            torrentsByID[$0] != nil
          }
          if batchTrackerReplaceTargetIDs.isEmpty {
            isBatchTrackerReplaceSheetPresented = false
          }
        }
        if let request = trackerEditorRequest, !isTrackerEditorRequestValid(request) {
          trackerEditorRequest = nil
        }
        if let request = pendingRemoval, !hasAllRemovalTargets(for: request) {
          pendingRemoval = nil
        }
        if let pendingPause = pendingPauseConfirmation {
          switch pendingPause {
          case .single(let id):
            if let torrent = torrentsByID[id], !torrent.status.isPaused {
              break
            }
            pendingPauseConfirmation = nil
          case .batch(let ids):
            let remainingIDs = ids.filter { id in
              guard let torrent = torrentsByID[id] else { return false }
              return !torrent.status.isPaused
            }
            if remainingIDs.isEmpty {
              pendingPauseConfirmation = nil
            } else if remainingIDs != ids {
              pendingPauseConfirmation = .batch(torrentIDs: remainingIDs)
            }
          case .all:
            if !torrents.contains(where: { !$0.status.isPaused }) {
              pendingPauseConfirmation = nil
            }
          }
        }
      }

      recordThroughputSample(at: now)
      lastSuccessfulRefreshAt = now

      if ptSafeModeEnabled, sessionConfig?.isPTSafe != true {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true)
      }
      consumePendingJumpTargetIfReady()

      if !Task.isCancelled,
        epoch == connectionEpoch,
        refreshGen == refreshGeneration,
        isInspectorPresented,
        selectedTorrentID != nil
      {
        let shouldSkipIdleInspectorRefresh =
          usedDelta
          && !torrentsChanged
          && canSkipIdleInspectorDetailsRefresh()
        if !shouldSkipIdleInspectorRefresh {
          await refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
        }
      }

      guard epoch == connectionEpoch else { return false }
      if !allNotifications.isEmpty {
        await deliverNotifications(allNotifications)
      }
      if !pushEvents.isEmpty {
        enqueuePushEvents(pushEvents)
      }
      guard !Task.isCancelled, epoch == connectionEpoch else { return false }
      await flushPendingAutoAddTorrentsIfNeeded()
      return !Task.isCancelled && epoch == connectionEpoch && refreshGen == refreshGeneration
    } catch {
      if Self.isCancellationError(error) {
        return false
      }
      if let rpcError = error as? TransmissionRPCError, rpcError == .profileChanged {
        return false
      }
      guard epoch == connectionEpoch, refreshGen == refreshGeneration else { return false }
      pendingJumpTarget = nil
      hasCompletedFullTorrentSync = false
      deltaTicksSinceFullSync = 0
      lastSuccessfulSyncAt = nil
      lastSyncedSessionState = nil
      pollingBackoff.recordFailure()
      currentBackoffDelay = pollingBackoff.nextDelay(baseInterval: pollingInterval)
      cancelInFlightInspectorDetailsRefresh()
      clearInspectorDetailCaches()
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let message = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      recordRPCError(error)
      connectionState = .disconnected(message)
      syncDockTile()
      sessionConfig = nil
      sessionStats = nil
      resetPortReachability()
      publishWidgetSnapshotIfNeeded(forceImmediate: true, connectionError: message)
      let disconnectPayload = notificationTracker.recordDisconnected(
        profileName: selectedProfile.name,
        address: selectedProfile.displayAddress,
        errorMessage: message,
        settings: notificationSettings
      )
      let disconnectPushEvent = pushEventTracker.recordDisconnected(
        serverID: selectedProfile.id,
        profileName: selectedProfile.name,
        address: selectedProfile.displayAddress,
        errorMessage: message,
        settings: pushNotificationSettings,
        now: nowProvider()
      )
      if selectedProfile.isLocalTransmission {
        await checkLocalDaemonStatus()
      }
      guard epoch == connectionEpoch else { return false }
      if let disconnectPayload {
        await deliverNotifications([disconnectPayload])
      }
      if let disconnectPushEvent {
        enqueuePushEvents([disconnectPushEvent])
      }
      return false
    }
  }

  func refreshSelectedTorrentPeers() async {
    await refreshSelectedTorrentInspectorDetails(forcePiecesFetch: false)
  }

  private func evaluateRefreshNotificationsAndPushEvents(
    usedDelta: Bool,
    torrentsChanged: Bool,
    deltaChangedTorrents: [Torrent],
    deltaRemovedIDs: [TorrentID],
    now: Date
  ) -> ([AppNotificationPayload], [PushNotificationEvent]) {
    notificationTracker.recordConnected()
    let hasPushTarget = pushNotificationSettings.hasActiveDeliveryTarget
    if hasPushTarget {
      pushEventTracker.recordConnected()
    }
    let lifecycleNotifications: [AppNotificationPayload]
    var pushEvents: [PushNotificationEvent] = []
    if usedDelta {
      lifecycleNotifications = notificationTracker.processTorrentDelta(
        updated: deltaChangedTorrents,
        removedIDs: deltaRemovedIDs,
        profileName: selectedProfile.name,
        settings: notificationSettings
      )
      if hasPushTarget {
        pushEvents = pushEventTracker.processTorrentDelta(
          updated: deltaChangedTorrents,
          removedIDs: deltaRemovedIDs,
          serverID: selectedProfile.id,
          profileName: selectedProfile.name,
          hitAndRunPolicy: hitAndRunPolicy,
          settings: pushNotificationSettings,
          now: now
        )
      }
    } else if !notificationTracker.hasBaseline || torrentsChanged {
      lifecycleNotifications = notificationTracker.processTorrentSnapshot(
        torrents,
        profileName: selectedProfile.name,
        settings: notificationSettings
      )
      if hasPushTarget {
        pushEvents = pushEventTracker.processTorrentSnapshot(
          torrents,
          serverID: selectedProfile.id,
          profileName: selectedProfile.name,
          hitAndRunPolicy: hitAndRunPolicy,
          settings: pushNotificationSettings,
          now: now
        )
      }
    } else {
      lifecycleNotifications = []
      if hasPushTarget {
        if !pushEventTracker.hasBaseline {
          pushEvents = pushEventTracker.processTorrentSnapshot(
            torrents,
            serverID: selectedProfile.id,
            profileName: selectedProfile.name,
            hitAndRunPolicy: hitAndRunPolicy,
            settings: pushNotificationSettings,
            now: now
          )
        } else {
          pushEvents = pushEventTracker.evaluatePendingPersistentTrackerErrors(
            serverID: selectedProfile.id,
            profileName: selectedProfile.name,
            settings: pushNotificationSettings,
            now: now
          )
        }
      }
    }
    return (lifecycleNotifications, pushEvents)
  }

  private func recordTransferHistoryAndQuotaAlerts(
    now: Date,
    isManual: Bool,
    effectiveForceFullSync: Bool,
    torrentsChanged: Bool,
    statsChanged: Bool
  ) -> [AppNotificationPayload] {
    let currentHourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start
    let currentTotalUploaded = max(0, sessionStats?.cumulativeStats.uploadedBytes ?? 0)
    let currentTotalDownloaded = max(0, sessionStats?.cumulativeStats.downloadedBytes ?? 0)
    let byteDeltaThreshold = Self.transferHistoryByteDeltaThreshold
    let hasSignificantByteDelta: Bool
    if let prevUp = lastTransferHistoryTotalUploaded,
      let prevDown = lastTransferHistoryTotalDownloaded
    {
      let upDelta =
        currentTotalUploaded >= prevUp ? (currentTotalUploaded - prevUp) : currentTotalUploaded
      let downDelta =
        currentTotalDownloaded >= prevDown
        ? (currentTotalDownloaded - prevDown)
        : currentTotalDownloaded
      hasSignificantByteDelta = upDelta >= byteDeltaThreshold || downDelta >= byteDeltaThreshold
    } else {
      hasSignificantByteDelta = false
    }
    let shouldRecordHistory: Bool =
      if let lastRecorded = lastTransferHistoryRecordedAt {
        isManual
          || effectiveForceFullSync
          || abs(now.timeIntervalSince(lastRecorded)) >= Self.transferHistoryRecordInterval
          || currentHourStart != lastTransferHistoryHourStart
          || (hasSignificantByteDelta
            && abs(now.timeIntervalSince(lastRecorded))
              >= Self.transferHistoryMinByteDeltaInterval)
      } else {
        true
      }
    let hasQuotaRelevantChange = torrentsChanged || statsChanged
    let quotaCooldownElapsed =
      lastQuotaAlertsRecomputedAt.map {
        abs(now.timeIntervalSince($0)) >= Self.quotaAlertMinRecomputeInterval
      } ?? true
    let shouldRecomputeQuota: Bool
    if trackerQuotaAlertPolicy.isEnabled {
      if isManual || effectiveForceFullSync || quotaAlertsNeedsRecompute {
        shouldRecomputeQuota = true
      } else if hasQuotaRelevantChange || quotaAlertsDeferredByCooldown {
        if quotaCooldownElapsed {
          shouldRecomputeQuota = true
        } else {
          quotaAlertsDeferredByCooldown = true
          shouldRecomputeQuota = false
        }
      } else {
        shouldRecomputeQuota = false
      }
    } else {
      clearDisabledQuotaAlertsState()
      shouldRecomputeQuota = false
    }

    let analyticsSnapshot: SeedingAnalyticsSnapshot? =
      (shouldRecordHistory || shouldRecomputeQuota) ? seedingAnalytics : nil

    if shouldRecordHistory, let analyticsSnapshot {
      let updatedHistory = transferHistoryStore.record(
        analytics: analyticsSnapshot,
        for: selectedProfileID,
        at: now
      )
      if updatedHistory != transferHistory {
        transferHistory = updatedHistory
      }
      lastTransferHistoryRecordedAt = now
      lastTransferHistoryHourStart = currentHourStart
      lastTransferHistoryTotalUploaded = currentTotalUploaded
      lastTransferHistoryTotalDownloaded = currentTotalDownloaded
    }

    if shouldRecomputeQuota, let analyticsSnapshot {
      quotaAlertsDeferredByCooldown = false
      lastQuotaAlertsRecomputedAt = now
      return recomputeQuotaAlerts(
        snapshot: analyticsSnapshot,
        deliverNotifications: true
      )
    }
    return []
  }

  private func scheduleBackgroundRefreshProbes(now: Date, epoch: Int) {
    if let config = sessionConfig,
      portReachability == .unknown
        || lastTestedPeerPort != config.peerPort
        || (pushNotificationSettings.hasActiveDeliveryTarget
          && pushNotificationSettings.triggers.notifyOnPortUnreachable
          && lastPortTestedAt.map { now.timeIntervalSince($0) >= 900 } ?? false),
      portTestTask == nil
    {
      schedulePortReachabilityCheck()
    }

    if pushNotificationSettings.hasActiveDeliveryTarget,
      pushNotificationSettings.triggers.notifyOnLowDiskSpace,
      let dir = sessionConfig?.downloadDir,
      !dir.isEmpty,
      diskSpaceCheckTask == nil,
      lastDiskSpaceAlertCheckAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true
    {
      lastDiskSpaceAlertCheckAt = now
      let rpcClient = client
      let serverID = selectedProfile.id
      let profileName = selectedProfile.name
      let settingsSnapshot = pushNotificationSettings
      let checkToken = UUID()
      diskSpaceCheckToken = checkToken
      diskSpaceCheckTask = Task { @MainActor [weak self] in
        guard let self else { return }
        defer {
          if self.diskSpaceCheckToken == checkToken {
            self.diskSpaceCheckTask = nil
            self.diskSpaceCheckToken = nil
          }
        }
        do {
          let freeSpace = try await rpcClient.getFreeSpace(path: dir)
          guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
          if let diskEvent = self.pushEventTracker.recordDiskFreeSpace(
            freeSpace,
            serverID: serverID,
            profileName: profileName,
            settings: settingsSnapshot,
            now: now
          ) {
            self.enqueuePushEvents([diskEvent])
          }
        } catch {
          guard !Task.isCancelled else { return }
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          Self.logger.debug("Low disk space check failed: \(redacted, privacy: .public)")
        }
      }
    }
  }

  func refreshSelectedTorrentInspectorDetails(
    forcePiecesFetch: Bool = false,
    forceFileStatsFetch: Bool = false
  ) async {
    inspectorDetailsTask?.cancel()
    inspectorDetailsTask = nil
    inspectorDetailsGeneration += 1
    let generation = inspectorDetailsGeneration
    await performSelectedTorrentInspectorDetailsRefresh(
      forcePiecesFetch: forcePiecesFetch,
      forceFileStatsFetch: forceFileStatsFetch,
      generation: generation
    )
  }

  private func scheduleSelectedTorrentInspectorDetailsRefresh() {
    inspectorDetailsTask?.cancel()
    inspectorDetailsGeneration += 1
    let generation = inspectorDetailsGeneration
    guard isInspectorPresented, selectedTorrentID != nil else {
      inspectorDetailsTask = nil
      return
    }
    inspectorDetailsTask = Task { [weak self] in
      guard let self, !Task.isCancelled, generation == self.inspectorDetailsGeneration else {
        return
      }
      guard self.isInspectorPresented, self.selectedTorrentID != nil else { return }
      await self.performSelectedTorrentInspectorDetailsRefresh(
        forcePiecesFetch: false,
        forceFileStatsFetch: false,
        generation: generation
      )
    }
  }

  private func cancelInFlightInspectorDetailsRefresh() {
    inspectorDetailsTask?.cancel()
    inspectorDetailsTask = nil
    inspectorDetailsGeneration += 1
    isLoadingSelectedTorrentFiles = false
    isLoadingSelectedTorrentPieceMap = false
  }

  private func canSkipIdleInspectorDetailsRefresh() -> Bool {
    guard let torrentID = selectedTorrentID,
      let currentTorrent = torrentsByID[torrentID]
    else {
      return false
    }
    let identityKey = currentTorrent.stableIdentityKey
    let hasCachedStaticFiles =
      selectedTorrentFilesID == torrentID
      && selectedTorrentFilesIdentityKey == identityKey
      && !selectedTorrentFiles.isEmpty
    let hasSyncedFileStats =
      hasCachedStaticFiles && selectedTorrentFileStats.count == selectedTorrentFiles.count
    let isPausedWithNoPeers =
      currentTorrent.status.isPaused
      && currentTorrent.peersConnected == 0
      && selectedTorrentPeersIdentityKey == identityKey
      && selectedTorrentPeers.isEmpty
    let hasCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == identityKey
    return hasCachedStaticFiles && hasSyncedFileStats && isPausedWithNoPeers && hasCachedPieceMap
  }

  private func performSelectedTorrentInspectorDetailsRefresh(
    forcePiecesFetch: Bool,
    forceFileStatsFetch: Bool,
    generation: Int
  ) async {
    guard !Task.isCancelled,
      generation == inspectorDetailsGeneration,
      let torrentID = selectedTorrentID,
      connectionState.isConnected
    else {
      return
    }
    let epoch = connectionEpoch
    let currentTorrent = torrentsByID[torrentID]
    let expectedIdentityKey = currentTorrent?.stableIdentityKey
    let hasCachedStaticFiles =
      selectedTorrentFilesID == torrentID
      && selectedTorrentFilesIdentityKey == expectedIdentityKey
      && !selectedTorrentFiles.isEmpty
    let shouldFetchStaticFiles = !hasCachedStaticFiles
    let hasSyncedFileStats =
      hasCachedStaticFiles && selectedTorrentFileStats.count == selectedTorrentFiles.count
    let isTorrentStableForFileStats =
      currentTorrent?.status.isPaused == true
      || (currentTorrent?.isCompleted == true && currentTorrent?.status != .check)
    let shouldFetchFileStats =
      forceFileStatsFetch || !hasSyncedFileStats || !isTorrentStableForFileStats
    let shouldFetchPeers =
      !(currentTorrent?.status.isPaused == true
      && (currentTorrent?.peersConnected ?? 0) == 0
      && selectedTorrentPeersIdentityKey == expectedIdentityKey
      && selectedTorrentPeers.isEmpty)
    let hasCompleteCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == expectedIdentityKey
      && selectedTorrentPieceMap?.isComplete == true
      && (currentTorrent?.isCompleted == true)
      && currentTorrent?.status != .check
    let hasPausedCachedPieceMap =
      selectedTorrentPieceMap?.torrentID == torrentID
      && selectedTorrentPieceMapIdentityKey == expectedIdentityKey
      && currentTorrent?.status.isPaused == true
    let shouldFetchPieces =
      forcePiecesFetch || (!hasCompleteCachedPieceMap && !hasPausedCachedPieceMap)

    if selectedTorrentFilesID != torrentID || selectedTorrentFilesIdentityKey != expectedIdentityKey
    {
      isLoadingSelectedTorrentFiles = true
    }
    if shouldFetchPieces,
      selectedTorrentPieceMap?.torrentID != torrentID
        || selectedTorrentPieceMapIdentityKey != expectedIdentityKey
    {
      isLoadingSelectedTorrentPieceMap = true
    }

    defer {
      if epoch == connectionEpoch,
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      {
        if isLoadingSelectedTorrentFiles {
          isLoadingSelectedTorrentFiles = false
        }
        if isLoadingSelectedTorrentPieceMap {
          isLoadingSelectedTorrentPieceMap = false
        }
        inspectorDetailsTask = nil
      }
    }

    do {
      guard await syncClientProfileIfNeeded(for: epoch),
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      else {
        return
      }
      let detailed = try await client.getTorrents(
        ids: [torrentID],
        includeFiles: shouldFetchStaticFiles,
        includeFileStats: shouldFetchFileStats,
        includePeers: shouldFetchPeers,
        includePieces: shouldFetchPieces
      )
      guard !Task.isCancelled,
        epoch == connectionEpoch,
        generation == inspectorDetailsGeneration,
        selectedTorrentID == torrentID
      else {
        return
      }
      guard let fetched = detailed.first else { return }
      let fetchedIdentityKey = fetched.stableIdentityKey
      if let expectedIdentityKey, fetchedIdentityKey != expectedIdentityKey {
        clearInspectorDetailCaches()
        return
      }
      if let liveTorrent = torrentsByID[torrentID],
        liveTorrent.stableIdentityKey != fetchedIdentityKey
      {
        clearInspectorDetailCaches()
        return
      }
      if shouldFetchStaticFiles && selectedTorrentFiles != fetched.files {
        selectedTorrentFiles = fetched.files
      }
      if shouldFetchFileStats {
        let adjustedFileStats = applyingOptimisticFileOverrides(
          to: fetched.fileStats,
          torrentID: torrentID
        )
        if selectedTorrentFileStats != adjustedFileStats {
          selectedTorrentFileStats = adjustedFileStats
        }
      }
      if selectedTorrentFilesID != torrentID {
        selectedTorrentFilesID = torrentID
      }
      if selectedTorrentFilesIdentityKey != fetchedIdentityKey {
        selectedTorrentFilesIdentityKey = fetchedIdentityKey
      }
      if shouldFetchPeers {
        if selectedTorrentPeers != fetched.peers {
          selectedTorrentPeers = fetched.peers
        }
        if selectedTorrentPeersIdentityKey != fetchedIdentityKey {
          selectedTorrentPeersIdentityKey = fetchedIdentityKey
        }
      }
      if shouldFetchPieces, let pieceMap = fetched.pieceMap {
        if selectedTorrentPieceMap != pieceMap {
          selectedTorrentPieceMap = pieceMap
        }
        if selectedTorrentPieceMapIdentityKey != fetchedIdentityKey {
          selectedTorrentPieceMapIdentityKey = fetchedIdentityKey
        }
      }
    } catch {
      // Inspector detail refresh is supplementary; keep existing snapshot on transient hiccup.
    }
  }

  // MARK: - PT Safe Mode Guard

  @discardableResult
  func enforcePTSafeModeIfNeeded(
    announceIfChanged: Bool = true,
    requireConnected: Bool = true
  ) async -> Bool {
    if requireConnected {
      guard connectionState.isConnected else { return false }
    }
    let epoch = connectionEpoch
    let sessionGenAtStart = sessionConfigGeneration
    guard await syncClientProfileIfNeeded(for: epoch) else { return false }
    do {
      let currentConfig = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return false }
      var didChangeConfig = false
      if sessionGenAtStart == sessionConfigGeneration {
        didChangeConfig = (sessionConfig != currentConfig)
        sessionConfigGeneration += 1
        sessionConfig = currentConfig
      }

      if !currentConfig.isPTSafe {
        let previouslyEnabled = currentConfig.unsafeProtocols
        sessionConfigGeneration += 1
        let mutationGen = sessionConfigGeneration
        try await withBoundClient(for: epoch) { client in
          try await client.enforcePTSafeMode()
        }
        guard epoch == connectionEpoch else { return false }
        let verified = try await withBoundClient(for: epoch) { client in
          try await client.getSession()
        }
        guard epoch == connectionEpoch else { return false }
        if mutationGen == sessionConfigGeneration {
          if sessionConfig != verified {
            didChangeConfig = true
          }
          sessionConfigGeneration += 1
          sessionConfig = verified
        }
        if didChangeConfig {
          publishWidgetSnapshotIfNeeded(forceImmediate: true)
        }

        if announceIfChanged {
          if verified.isPTSafe {
            showNotice(
              L10n.format(
                "PT Safe Mode locked: disabled %@",
                previouslyEnabled.joined(separator: ", ")
              ),
              style: .success
            )
          } else {
            showNotice(
              L10n.format(
                "Daemon still reports %@ enabled",
                verified.unsafeProtocols.joined(separator: ", ")
              ),
              style: .warning
            )
          }
        }
        return verified.isPTSafe
      }
      if didChangeConfig {
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      if announceIfChanged {
        let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        showNotice(
          L10n.format("Could not enforce PT Safe Mode: %@", redacted),
          style: .error
        )
      }
      return false
    }
  }

  private func verifyOrEnforcePTSafeModeForActiveTransfer(epoch: Int) async -> Bool {
    guard ptSafeModeEnabled else { return true }
    let isSafe = await enforcePTSafeModeIfNeeded(announceIfChanged: false, requireConnected: false)
    guard epoch == connectionEpoch else { return false }
    return isSafe
  }

  private func blockedResumeNoticeMessage() -> String {
    if let unsafe = sessionConfig?.unsafeProtocols, !unsafe.isEmpty {
      return L10n.format(
        "Blocked resuming torrents because PT Safe Mode could not disable %@.",
        unsafe.joined(separator: ", ")
      )
    }
    return L10n.string("Blocked resuming torrents because PT Safe Mode could not be verified.")
  }

  func enforcePTSafeModeNow() async {
    let epoch = connectionEpoch
    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.enforcePTSafeMode()
      }
      guard epoch == connectionEpoch else { return }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return }
      if mutationGen == sessionConfigGeneration {
        sessionConfigGeneration += 1
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      if verified.isPTSafe {
        showNotice(
          L10n.string("PT Safe Mode active: DHT, PEX, and LPD are disabled."),
          style: .success
        )
        await flushPendingAutoAddTorrentsIfNeeded()
      } else {
        showNotice(
          L10n.format(
            "Warning: %@ still enabled.",
            verified.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to update daemon settings: %@", redacted),
        style: .error
      )
    }
  }

  // MARK: - Port Reachability & Disk Space

  func schedulePortReachabilityCheck() {
    guard connectionState.isConnected, portTestTask == nil else { return }
    portTestGeneration += 1
    let generation = portTestGeneration
    portTestTask = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
  }

  func testPortReachability() async {
    guard connectionState.isConnected else { return }
    portTestTask?.cancel()
    portTestGeneration += 1
    let generation = portTestGeneration
    let task = Task { [weak self] in
      guard let self else { return }
      await self.performPortReachabilityCheck(generation: generation)
    }
    portTestTask = task
    await task.value
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    let result = try await client.getFreeSpace(path: path)
    guard epoch == connectionEpoch else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    return result
  }

  private func performPortReachabilityCheck(generation: Int) async {
    let epoch = connectionEpoch
    guard !Task.isCancelled,
      epoch == connectionEpoch,
      generation == portTestGeneration,
      connectionState.isConnected
    else {
      return
    }

    let checkedPort = sessionConfig?.peerPort
    portReachability = .testing
    defer {
      if generation == portTestGeneration {
        portTestTask = nil
        if portReachability.isTesting {
          portReachability = nonTestingPortReachability
        }
      }
    }

    do {
      guard await syncClientProfileIfNeeded(for: epoch), generation == portTestGeneration else {
        return
      }
      let isOpen = try await client.portTest()
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      let resolved: PortReachability = isOpen ? .open : .closed
      let now = nowProvider()
      lastTestedPeerPort = checkedPort
      lastPortTestedAt = now
      nonTestingPortReachability = resolved
      portReachability = resolved
      if let portEvent = pushEventTracker.recordPortReachability(
        resolved,
        peerPort: checkedPort,
        serverID: selectedProfile.id,
        profileName: selectedProfile.name,
        settings: pushNotificationSettings,
        now: now
      ) {
        enqueuePushEvents([portEvent])
      }
    } catch {
      guard !Task.isCancelled, epoch == connectionEpoch, generation == portTestGeneration else {
        return
      }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      let rawMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let message = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      recordRPCError(error)
      let resolved: PortReachability = .failed(message)
      lastTestedPeerPort = checkedPort
      nonTestingPortReachability = resolved
      portReachability = resolved
    }
  }

  private func cancelInFlightPortTest() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    if portReachability.isTesting {
      portReachability = nonTestingPortReachability
    }
  }

  private func resetPortReachability() {
    portTestTask?.cancel()
    portTestTask = nil
    portTestGeneration += 1
    nonTestingPortReachability = .unknown
    portReachability = .unknown
    lastPortTestedAt = nil
    lastTestedPeerPort = nil
  }

  // MARK: - Server Profile Management

  private func resetActiveServerState(clearTorrentsAndUI: Bool) -> Int {
    connectionEpoch += 1
    activeQBitSyncCount = 0
    sessionConfigGeneration += 1
    refreshGeneration += 1
    pollingTask?.cancel()
    pollingTask = nil
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    profileMetadataSyncTask?.cancel()
    profileMetadataSyncTask = nil
    pendingJumpTarget = nil
    clearInFlightActionsAndOverlays()
    pollTickCount = 0
    hasCompletedFullTorrentSync = false
    deltaTicksSinceFullSync = 0
    pendingForceFullSync = true
    pendingForceSessionFetch = true
    lastSuccessfulSyncAt = nil
    lastSyncedSessionState = nil
    pollingBackoff.reset()
    currentBackoffDelay = nil
    notificationTracker.reset()
    pushEventTracker.resetActiveServerBaseline()
    lastDiskSpaceAlertCheckAt = nil
    diskSpaceCheckTask?.cancel()
    diskSpaceCheckTask = nil
    diskSpaceCheckToken = nil
    cancelActiveReclaimReportBuild()
    cachedReclaimReport = nil
    cachedPayloadGroups = nil
    activePayloadGrouping?.cancel()
    activePayloadGrouping = nil
    cancelActivePushDispatchTasks()
    activeQuotaAlerts = []
    lastTransferHistoryRecordedAt = nil
    lastTransferHistoryHourStart = nil
    lastTransferHistoryTotalUploaded = nil
    lastTransferHistoryTotalDownloaded = nil
    quotaAlertsNeedsRecompute = true
    quotaAlertsDeferredByCooldown = false
    lastQuotaAlertsRecomputedAt = nil
    transferHistoryStore.flushAsync()
    transferHistory = transferHistoryStore.history(for: selectedProfileID)
    resetPortReachability()
    lastRPCErrorCategory = .none

    if clearTorrentsAndUI {
      cachedDirectorySuggestions = nil
      torrents = []
      sessionStats = nil
      sessionConfig = nil
      cancelInFlightInspectorDetailsRefresh()
      clearInspectorDetailCaches()
      frozenTorrentOrderKeys = nil
      isTorrentContextMenuOpen = false
      contextMenuHighlightedTorrentID = nil
      lastInspectedTorrentID = nil
      lastInspectedTorrentIdentityKey = nil
      sidebarFilter = .status(.all)
      selectedTorrentIDs = []
      selectionAnchorID = nil
      selectionFocusID = nil
      setKeyboardScrollTarget(nil)
      pendingRemoval = nil
      pendingPauseConfirmation = nil
      isLabelEditorPresented = false
      labelEditorTargetIDs = []
      isMoveDataSheetPresented = false
      moveDataTargetIDs = []
      trackerEditorRequest = nil
      isBatchTrackerReplaceSheetPresented = false
      batchTrackerReplaceTargetIDs = []
      switch pendingMainWindowSheet {
      case .labelEditor, .moveData, .trackerEditor, .batchTrackerReplace, .removal,
        .pauseConfirmation:
        pendingMainWindowSheet = nil
      default:
        break
      }
    }

    isUpdatingGlobalBandwidth = false
    isUpdatingDaemonSettings = false
    if !selectedProfile.isLocalTransmission {
      localDaemonStatus = .unknown
      isStartingLocalDaemon = false
    }
    invalidateActiveFleetSummaries()
    lastSuccessfulRefreshAt = nil
    resetThroughputHistories()
    connectionState = .connecting
    syncFleetTelemetryCaches()
    syncDockTile()
    cancelPendingWidgetSnapshotWrites()
    publishWidgetSnapshotIfNeeded(forceImmediate: true)
    return connectionEpoch
  }

  private func scheduleProfileSynchronization(
    profile: ServerProfile,
    epoch: Int,
    checkLocalDaemon: Bool
  ) {
    profileSwitchTask = Task { [weak self] in
      guard let self else { return }
      guard await self.syncClientProfileIfNeeded(for: epoch) else { return }
      guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
      if self.isPollingDesired {
        self.profileSwitchTask = nil
        self.startPolling(initialManualRefresh: false)
      } else if self.lastRefreshStartedEpoch != epoch {
        await self.refresh(forceSessionFetch: true, forceFullSync: true)
      }
      if checkLocalDaemon && profile.isLocalTransmission {
        guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
        await self.checkLocalDaemonStatus()
      }
    }
  }

  func selectSidebarFilter(_ filter: SidebarFilter) {
    isFleetOverviewActive = false
    sidebarFilter = filter
  }

  func selectProfile(_ id: UUID) {
    guard let profile = profilesByID[id] ?? profiles.first(where: { $0.id == id }) else { return }
    if id == selectedProfileID {
      isFleetOverviewActive = false
      pendingJumpTarget = nil
      return
    }
    selectedProfileID = id
    isFleetOverviewActive = false
    pendingJumpTarget = nil
    backgroundFleetSnapshots.removeValue(forKey: id)
    let epoch = resetActiveServerState(clearTorrentsAndUI: true)
    scheduleProfileSynchronization(profile: profile, epoch: epoch, checkLocalDaemon: true)
    reconcileFleetMonitor()
  }

  func hasPendingCredentialSave(for profileID: UUID) -> Bool {
    pendingCredentialSaveIDs.contains(profileID)
  }

  func hasFailedCredentialLoad(for profileID: UUID) -> Bool {
    failedCredentialLoadIDs.contains(profileID)
  }

  @discardableResult
  func retryPendingCredentialSaves() -> Bool {
    retryPendingCredentialSavesInternal()
    return pendingCredentialSaveIDs.isEmpty
  }

  @discardableResult
  func updateProfile(
    _ updated: ServerProfile,
    clearStoredPasswordIfEmpty: Bool = false
  ) -> CredentialSaveStatus {
    let previousProfile = profiles.first(where: { $0.id == updated.id })
    let status = syncCredentialStore(
      for: updated,
      clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty
    )
    do {
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      if let index = profiles.firstIndex(where: { $0.id == updated.id }) {
        profiles[index] = updated
      } else {
        profiles.append(updated)
      }
    }

    let endpointOrCredentialsChanged = Self.connectionOrCredentialsChanged(
      from: previousProfile,
      to: updated
    )
    if updated.id == selectedProfileID {
      if endpointOrCredentialsChanged {
        let epoch = resetActiveServerState(clearTorrentsAndUI: true)
        scheduleProfileSynchronization(
          profile: updated,
          epoch: epoch,
          checkLocalDaemon: updated.isLocalTransmission
        )
      } else {
        if previousProfile?.name != updated.name {
          publishWidgetSnapshotIfNeeded(forceImmediate: true)
        }
        let epoch = connectionEpoch
        profileMetadataSyncTask?.cancel()
        profileMetadataSyncTask = Task { [weak self] in
          guard let self else { return }
          guard !Task.isCancelled,
            epoch == self.connectionEpoch,
            self.selectedProfileID == updated.id
          else {
            return
          }
          await self.client.updateProfile(updated)
        }
      }
    }
    if !updated.fleetMonitoringEnabled || updated.id == selectedProfileID
      || endpointOrCredentialsChanged
    {
      backgroundFleetSnapshots.removeValue(forKey: updated.id)
    }
    reconcileFleetMonitor()
    return status
  }

  @discardableResult
  func clearStoredPassword(for profileID: UUID) -> CredentialSaveStatus {
    let status: CredentialSaveStatus
    do {
      try credentialStore.deletePassword(for: profileID)
      pendingCredentialMigrationIDs.remove(profileID)
      pendingCredentialSaveIDs.remove(profileID)
      failedCredentialLoadIDs.remove(profileID)
      status = .saved
    } catch {
      pendingCredentialSaveIDs.insert(profileID)
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to delete RPC credential from Keychain: \(errorDesc, privacy: .public)"
      )
      showNotice(
        L10n.format(
          "Could not clear RPC password from Keychain: %@",
          errorDesc
        ),
        style: .error
      )
      status = .failed(errorDesc)
    }

    if let index = profiles.firstIndex(where: { $0.id == profileID }) {
      let hadPassword = !profiles[index].password.isEmpty
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      profiles[index].password = ""
      let updated = profiles[index]
      if profileID == selectedProfileID, hadPassword {
        let epoch = resetActiveServerState(clearTorrentsAndUI: true)
        if isPollingDesired {
          scheduleProfileSynchronization(profile: updated, epoch: epoch, checkLocalDaemon: false)
        } else {
          profileSwitchTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled,
              epoch == self.connectionEpoch,
              self.selectedProfileID == profileID
            else {
              return
            }
            _ = await self.syncClientProfileIfNeeded(for: epoch)
          }
        }
      } else if profileID != selectedProfileID && hadPassword {
        backgroundFleetSnapshots.removeValue(forKey: profileID)
      }
      reconcileFleetMonitor()
    }

    return status
  }

  @discardableResult
  func addProfile(_ profile: ServerProfile, selectImmediately: Bool = false) -> CredentialSaveStatus
  {
    let status = syncCredentialStore(for: profile, clearStoredPasswordIfEmpty: false)
    do {
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      profiles.append(profile)
    }
    if selectImmediately {
      selectProfile(profile.id)
    } else {
      reconcileFleetMonitor()
    }
    return status
  }

  func deleteProfile(_ id: UUID) {
    guard profiles.count > 1 else { return }
    deleteCredentialFromStore(for: id)
    transferHistoryStore.removeHistory(for: id)
    backgroundFleetSnapshots.removeValue(forKey: id)
    lastAppliedFleetSequenceByProfileID.removeValue(forKey: id)
    if pendingJumpTarget?.profileID == id {
      pendingJumpTarget = nil
    }
    profiles.removeAll { $0.id == id }
    if profiles.count <= 1 {
      isFleetOverviewActive = false
    }
    if selectedProfileID == id, let first = profiles.first {
      selectProfile(first.id)
    } else {
      reconcileFleetMonitor()
    }
  }

  func addDownloadDirPreset(_ path: String) {
    guard let normalized = DownloadDirectoryCatalog.normalizePath(path),
      let index = profiles.firstIndex(where: { $0.id == selectedProfileID })
    else { return }
    let alreadyExists = profiles[index].downloadDirPresets.contains {
      DownloadDirectoryCatalog.normalizePath($0) == normalized
    }
    if !alreadyExists {
      profiles[index].downloadDirPresets.append(normalized)
    }
  }

  func testConnection(for profile: ServerProfile) async -> Result<
    SessionConfig, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      let config = try await testClient.getSession()
      return .success(config)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  // MARK: - Onboarding & Launch at Login

  static func shouldPresentOnboardingOnLaunch(userDefaults: UserDefaults) -> Bool {
    if userDefaults.object(forKey: Keys.hasCompletedOnboarding) != nil {
      return !userDefaults.bool(forKey: Keys.hasCompletedOnboarding)
    }
    if userDefaults.data(forKey: Keys.profiles) != nil {
      return false
    }
    return true
  }

  func openOnboardingWizard() {
    refreshLaunchAtLoginStatus()
    if !isMainWindowOpen {
      pendingMainWindowSheet = .onboarding
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isOnboardingPresented else { return }
    isOnboardingPresented = true
    requestMainWindowFocus()
  }

  func dismissOnboarding() {
    hasCompletedOnboarding = true
    isOnboardingPresented = false
    if pollingTask == nil && !isPollingDesired {
      startPolling()
    }
  }

  @discardableResult
  func applyOnboardingServerProfile(
    _ profile: ServerProfile,
    isRemote: Bool
  ) -> CredentialSaveStatus {
    let targetIndex: Int? =
      if selectedProfile.isLocal == !isRemote,
        let selectedIndex = profiles.firstIndex(where: { $0.id == selectedProfileID })
      {
        selectedIndex
      } else if !isRemote {
        profiles.firstIndex(where: { $0.isLocal })
      } else {
        profiles.firstIndex(where: {
          !$0.isLocal && ($0.id == profile.id || $0.matchesEndpoint(of: profile))
        })
      }

    if let targetIndex {
      let existing = profiles[targetIndex]
      var updated = profile
      updated.id = existing.id
      if !existing.downloadDirPresets.isEmpty {
        updated.downloadDirPresets = existing.downloadDirPresets
      }
      if updated.remotePathMappings.isEmpty && !existing.remotePathMappings.isEmpty {
        updated.remotePathMappings = existing.remotePathMappings
      }
      if !isRemote {
        updated.name = existing.name
      }
      let status = updateProfile(updated)
      if updated.id != selectedProfileID {
        selectProfile(updated.id)
      }
      return status
    }

    return addProfile(profile, selectImmediately: true)
  }

  func enforcePTSafeMode(for profile: ServerProfile) async -> Result<
    SessionConfig, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      try await testClient.enforcePTSafeMode()
      let config = try await testClient.getSession()
      return .success(config)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  func fetchFreeSpace(for profile: ServerProfile, path: String) async -> Result<
    FreeSpaceResult, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      let result = try await testClient.getFreeSpace(path: path)
      return .success(result)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  @discardableResult
  func applyOnboardingStep2(
    ptSafeMode: Bool,
    downloadDir: String?,
    launchAtLogin: Bool
  ) async -> Bool {
    let epoch = connectionEpoch
    ptSafeModeEnabled = ptSafeMode

    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedDir.isEmpty {
      addDownloadDirPreset(trimmedDir)
    }

    if launchAtLoginStatus != .unavailable, launchAtLogin != isLaunchAtLoginEnabled {
      setLaunchAtLogin(launchAtLogin)
    }

    _ = await syncClientProfileIfNeeded(for: epoch)
    guard epoch == connectionEpoch else { return false }

    let testResult = await testConnection(for: selectedProfile)
    guard epoch == connectionEpoch else { return false }
    switch testResult {
    case .success(var currentConfig):
      sessionConfigGeneration += 1
      let mutationGen = sessionConfigGeneration
      var ptSafeEnforcementFailed = false
      if ptSafeMode && !currentConfig.isPTSafe {
        do {
          try await withBoundClient(for: epoch) { client in
            try await client.enforcePTSafeMode()
          }
        } catch {
          guard epoch == connectionEpoch else { return false }
          if Self.isCancellationOrProfileChange(error) {
            return false
          }
          ptSafeEnforcementFailed = true
          recordRPCError(error)
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          showNotice(
            L10n.format("Failed to enforce PT Safe Mode: %@", redacted),
            style: .error
          )
        }
        guard epoch == connectionEpoch else { return false }
      }
      if !trimmedDir.isEmpty && trimmedDir != currentConfig.downloadDir {
        do {
          try await withBoundClient(for: epoch) { client in
            try await client.setSession(SessionUpdate(downloadDir: trimmedDir))
          }
        } catch {
          guard epoch == connectionEpoch else { return false }
          if Self.isCancellationOrProfileChange(error) {
            return false
          }
          recordRPCError(error)
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          showNotice(
            L10n.format("Could not update default save folder: %@", redacted),
            style: .error
          )
        }
        guard epoch == connectionEpoch else { return false }
      }
      do {
        currentConfig = try await withBoundClient(for: epoch) { client in
          try await client.getSession()
        }
      } catch {
        if Self.isCancellationOrProfileChange(error) {
          return false
        }
        let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        Self.logger.warning(
          "Could not refresh session after onboarding: \(redacted, privacy: .public)"
        )
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = currentConfig
      }
      if ptSafeMode && !currentConfig.isPTSafe && !ptSafeEnforcementFailed {
        showNotice(
          L10n.format(
            "Daemon still reports %@ enabled",
            currentConfig.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    case .failure(let error):
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      let rawDetail = error.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.warning(
        "Onboarding connection check failed: \(redacted, privacy: .public)"
      )
      if ptSafeMode {
        showNotice(
          L10n.format(
            "Could not reach daemon (%@). PT Safe Mode will be enforced on first connect.",
            redacted
          ),
          style: .warning
        )
      } else {
        showNotice(
          L10n.format(
            "Could not reach daemon (%@). Settings saved locally.",
            redacted
          ),
          style: .warning
        )
      }
    }

    guard epoch == connectionEpoch else { return false }
    hasCompletedOnboarding = true
    isOnboardingPresented = false
    if pollingTask == nil && !isPollingDesired {
      startPolling()
    } else {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    }
    return true
  }

  func refreshLaunchAtLoginStatus() {
    launchAtLoginStatus = launchAtLoginService.status
  }

  @discardableResult
  func setLaunchAtLogin(_ enabled: Bool) -> Bool {
    do {
      let updatedStatus = try launchAtLoginService.setEnabled(enabled)
      launchAtLoginStatus = updatedStatus
      if updatedStatus == .requiresApproval {
        showNotice(
          L10n.string(
            "Approve PurePT in System Settings → Login Items to finish enabling Launch at Login."
          ),
          style: .info
        )
      }
      return true
    } catch {
      refreshLaunchAtLoginStatus()
      showNotice(
        L10n.format("Could not update Launch at Login: %@", error.localizedDescription),
        style: .error
      )
      return false
    }
  }

  func openSystemSettingsLoginItems() {
    launchAtLoginService.openSystemSettingsLoginItems()
  }

  // MARK: - Torrent Actions

  func toggleStartPause(for torrent: Torrent, bypassHitAndRunConfirmation: Bool = false) async {
    if torrent.status.isPaused {
      await startTorrents([torrent])
    } else {
      await pauseTorrents([torrent], bypassHitAndRunConfirmation: bypassHitAndRunConfirmation)
    }
  }

  func toggleStartPauseSelected() async {
    let targets = selectedTorrents
    guard !targets.isEmpty else { return }
    if targets.count == 1, let single = targets.first {
      await toggleStartPause(for: single)
      return
    }
    let allPaused = targets.allSatisfy { $0.status.isPaused }
    if allPaused {
      await startTorrents(targets)
    } else {
      await pauseTorrents(targets)
    }
  }

  private enum OptimisticStartStopMode {
    case start
    case pause
  }

  private func applyOptimisticStartStopOverlays(
    for targets: [Torrent],
    mode: OptimisticStartStopMode
  ) -> [TorrentID: Torrent] {
    var snapshotsByID: [TorrentID: Torrent] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    snapshotsByID.reserveCapacity(targets.count)
    optimisticByID.reserveCapacity(targets.count)

    for target in targets {
      let current = torrentsByID[target.id] ?? target
      snapshotsByID[current.id] = current
      var overlay = activeOptimisticTorrentOverlays[current.id] ?? OptimisticTorrentOverlay()
      switch mode {
      case .start:
        let nextStatus: TorrentStatus = current.isCompleted ? .seed : .download
        overlay.status = nextStatus
        overlay.rateDownload = nil
        overlay.rateUpload = nil
        overlay.eta = nil
        activeOptimisticTorrentOverlays[current.id] = overlay
        optimisticByID[current.id] = current.updatingOptimisticFields(status: nextStatus)
      case .pause:
        overlay.status = .stopped
        overlay.rateDownload = 0
        overlay.rateUpload = 0
        overlay.eta = -1
        activeOptimisticTorrentOverlays[current.id] = overlay
        optimisticByID[current.id] = current.updatingOptimisticFields(
          status: .stopped,
          rateDownload: 0,
          rateUpload: 0,
          eta: -1
        )
      }
    }
    applyOptimisticTorrentUpdates(optimisticByID)
    return snapshotsByID
  }

  private func executeOptimisticStartStop(
    epoch: Int,
    targets: [Torrent],
    ids: [TorrentID],
    keys: [InFlightActionKey],
    mode: OptimisticStartStopMode,
    rpcAction: () async throws -> Void,
    onSuccessNotice: () -> (message: String, style: ActionNotice.Style),
    errorNoticePrefix: (String) -> String
  ) async {
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    if mode == .start && ptSafeModeEnabled {
      let isSafe = await verifyOrEnforcePTSafeModeForActiveTransfer(epoch: epoch)
      guard epoch == connectionEpoch else { return }
      if !isSafe {
        clearStartStopOptimisticState(for: ids, keys: keys)
        showNotice(blockedResumeNoticeMessage(), style: .warning)
        return
      }
    }

    let snapshotsByID = applyOptimisticStartStopOverlays(for: targets, mode: mode)

    do {
      try await rpcAction()
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearStartStopOptimisticState(for: ids, keys: keys)
      let notice = onSuccessNotice()
      showNotice(notice.message, style: notice.style)
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearStartStopOptimisticState(for: ids, keys: keys)
      rollbackStatusFields(from: snapshotsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(errorNoticePrefix(redacted), style: .error)
    }
  }

  func startTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !inFlightActionKeys.contains(.startStopAll) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let pausedTargets = uniqueTargets.filter { $0.status.isPaused }
    let effectiveTargets = pausedTargets.isEmpty ? uniqueTargets : pausedTargets
    let eligibleTargets = effectiveTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: ids,
      keys: keys,
      mode: .start,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.startTorrents(ids: ids)
        }
      },
      onSuccessNotice: {
        if eligibleTargets.count == 1, let first = eligibleTargets.first {
          return (L10n.format("Resumed %@", first.name), .info)
        }
        return (L10n.format("Resumed %lld torrents", eligibleTargets.count), .info)
      },
      errorNoticePrefix: { L10n.format("Action failed: %@", $0) }
    )
  }

  func pauseTorrents(
    _ targets: [Torrent],
    bypassHitAndRunConfirmation: Bool = false
  ) async {
    let epoch = connectionEpoch
    let runningTargets = deduplicatedTorrents(targets).filter { !$0.status.isPaused }
    guard !runningTargets.isEmpty else { return }

    let protectedRunning = runningTargets.filter { hitAndRunEvaluation(for: $0).isProtected }
    if !protectedRunning.isEmpty,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      if runningTargets.count == 1, let single = runningTargets.first {
        presentPauseConfirmation(.single(torrentID: single.id))
      } else {
        presentPauseConfirmation(.batch(torrentIDs: runningTargets.map(\.id)))
      }
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let eligibleTargets = runningTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !inFlightActionKeys.contains(.startStopAll), !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: ids,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: ids)
        }
      },
      onSuccessNotice: {
        if eligibleTargets.count == 1, let first = eligibleTargets.first {
          let evaluation = self.hitAndRunEvaluation(for: first)
          if evaluation.isProtected {
            return (
              L10n.format(
                "Paused %@ · H&R needs %@",
                first.name,
                evaluation.shortRemainingSummary
              ),
              .warning
            )
          }
          return (L10n.format("Paused %@", first.name), .info)
        }
        if !protectedRunning.isEmpty {
          let key =
            protectedRunning.count == 1
            ? "Paused %lld torrents · %lld H&R-protected torrent below target"
            : "Paused %lld torrents · %lld H&R-protected torrents below target"
          return (L10n.format(key, eligibleTargets.count, protectedRunning.count), .warning)
        }
        return (L10n.format("Paused %lld torrents", eligibleTargets.count), .info)
      },
      errorNoticePrefix: { L10n.format("Action failed: %@", $0) }
    )
  }

  func startAllTorrents() async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !hasActiveStartStopAction else { return }
    let pausedTargets = torrents.filter { $0.status.isPaused }
    let ids = pausedTargets.map(\.id)
    let keys = [InFlightActionKey.startStopAll] + ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: pausedTargets,
      ids: ids,
      keys: keys,
      mode: .start,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.startTorrents(ids: nil)
        }
      },
      onSuccessNotice: { (L10n.string("Resumed all torrents"), .success) },
      errorNoticePrefix: { L10n.format("Failed to resume all: %@", $0) }
    )
  }

  func pauseAllTorrents(bypassHitAndRunConfirmation: Bool = false) async {
    let epoch = connectionEpoch
    let protectedRunningCount = torrents.reduce(0) { partial, torrent in
      guard !torrent.status.isPaused else { return partial }
      return partial + (hitAndRunEvaluation(for: torrent).isProtected ? 1 : 0)
    }

    if protectedRunningCount > 0,
      hitAndRunPolicy.confirmBeforePausingProtected,
      !bypassHitAndRunConfirmation
    {
      presentPauseConfirmation(.all)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !hasActiveStartStopAction else { return }
    let runningTargets = torrents.filter { !$0.status.isPaused }
    let ids = runningTargets.map(\.id)
    let keys = [InFlightActionKey.startStopAll] + ids.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: runningTargets,
      ids: ids,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: nil)
        }
      },
      onSuccessNotice: {
        if protectedRunningCount > 0 {
          let key =
            protectedRunningCount == 1
            ? "Paused all torrents · %lld H&R-protected torrent below target"
            : "Paused all torrents · %lld H&R-protected torrents below target"
          return (L10n.format(key, protectedRunningCount), .warning)
        }
        return (L10n.string("Paused all torrents"), .info)
      },
      errorNoticePrefix: { L10n.format("Failed to pause all: %@", $0) }
    )
  }

  func pauseNonProtectedTorrents(from targets: [Torrent]? = nil) async {
    let epoch = connectionEpoch
    let pool: [Torrent]
    if let targets {
      var seenIDs = Set<TorrentID>()
      pool = targets.compactMap { target in
        guard seenIDs.insert(target.id).inserted else { return nil }
        return torrentsByID[target.id]
      }
    } else {
      pool = torrents
    }
    let nonProtectedTargets = pool.filter {
      !$0.status.isPaused && !hitAndRunEvaluation(for: $0).isProtected
    }

    guard !nonProtectedTargets.isEmpty else {
      showNotice(L10n.string("All active torrents are H&R protected"), style: .info)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let eligibleTargets = nonProtectedTargets.filter {
      !inFlightActionKeys.contains(.startStop($0.id))
    }
    guard !inFlightActionKeys.contains(.startStopAll), !eligibleTargets.isEmpty else { return }
    let nonProtectedIDs = eligibleTargets.map(\.id)
    let keys = nonProtectedIDs.map { InFlightActionKey.startStop($0) }

    await executeOptimisticStartStop(
      epoch: epoch,
      targets: eligibleTargets,
      ids: nonProtectedIDs,
      keys: keys,
      mode: .pause,
      rpcAction: {
        try await self.withBoundClient(for: epoch) { client in
          try await client.stopTorrents(ids: nonProtectedIDs)
        }
      },
      onSuccessNotice: {
        let key =
          nonProtectedIDs.count == 1
          ? "Paused %lld non-H&R torrent"
          : "Paused %lld non-H&R torrents"
        return (L10n.format(key, nonProtectedIDs.count), .success)
      },
      errorNoticePrefix: { L10n.format("Failed to pause torrents: %@", $0) }
    )
  }

  private func matchesOriginatingContext(
    expectedProfileID: UUID?,
    expectedEpoch: Int?,
    epoch: Int
  ) -> Bool {
    guard connectionState.isConnected, epoch == connectionEpoch else { return false }
    if let expectedProfileID, expectedProfileID != selectedProfileID {
      return false
    }
    if let expectedEpoch, expectedEpoch != epoch {
      return false
    }
    return true
  }

  func updateTorrentSeedingLimits(
    for torrent: Torrent,
    update: TorrentSeedingLimitsUpdate,
    expectedProfileID: UUID? = nil,
    expectedEpoch: Int? = nil
  ) async {
    let epoch = connectionEpoch
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      ),
      torrentsByID[torrent.id] != nil
    else { return }
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      ),
      torrentsByID[torrent.id] != nil
    else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentSeedingLimits(ids: [torrent.id], update: update)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if let refreshed = torrentsByID[torrent.id] {
        let eval = hitAndRunEvaluation(for: refreshed)
        if let conflict = eval.daemonLimitConflictWarning(for: refreshed, session: sessionConfig) {
          showNotice(L10n.format("Limits updated · Warning: %@", conflict), style: .warning)
          return
        }
      }
      showNotice(L10n.format("Updated seeding limits for %@", torrent.name), style: .success)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update seeding limits: %@", redacted),
        style: .error
      )
    }
  }

  // MARK: - Global Bandwidth & Turtle Mode

  func applyExternalSessionConfig(_ config: SessionConfig) {
    sessionConfigGeneration += 1
    sessionConfig = config
    publishWidgetSnapshotIfNeeded(forceImmediate: true)
    if ptSafeModeEnabled && !config.isPTSafe && !isOnboardingPresented {
      Task { [weak self] in
        await self?.enforcePTSafeModeIfNeeded(announceIfChanged: true, requireConnected: false)
      }
    }
  }

  func toggleTurtleMode() async {
    await setTurtleModeEnabled(!isTurtleModeEnabled)
  }

  func setTurtleModeEnabled(_ enabled: Bool) async {
    guard connectionState.isConnected else { return }
    if enabled, let config = sessionConfig,
      config.altSpeedDown < 1 || config.altSpeedUp < 1
    {
      showNotice(
        L10n.string(
          "Set Turtle Mode download and upload caps to at least 1 KB/s before enabling."
        ),
        style: .error
      )
      return
    }
    let update = SessionUpdate(altSpeedEnabled: enabled)
    let message: String
    if enabled, let config = sessionConfig {
      let down = Formatters.speedLimitKBps(config.altSpeedDown)
      let up = Formatters.speedLimitKBps(config.altSpeedUp)
      message = L10n.format("Turtle Mode enabled (↓ %@ · ↑ %@)", down, up)
    } else if enabled {
      message = L10n.string("Turtle Mode enabled")
    } else {
      message = L10n.string("Turtle Mode disabled")
    }
    _ = await updateGlobalBandwidth(update, successMessage: message)
  }

  @discardableResult
  func updateGlobalBandwidth(_ update: SessionUpdate, successMessage: String? = nil) async -> Bool {
    guard connectionState.isConnected else { return false }

    // Preserve PT Safe Mode invariant: global bandwidth updates never alter DHT/PEX/LPD flags.
    var sanitized = update
    sanitized.dhtEnabled = nil
    sanitized.pexEnabled = nil
    sanitized.lpdEnabled = nil

    do {
      try TransmissionRPCClient.validateSessionUpdate(sanitized)
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(L10n.format("Could not update bandwidth limits: %@", detail), style: .error)
      return false
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch), connectionState.isConnected else {
      return false
    }
    isUpdatingGlobalBandwidth = true
    defer {
      if epoch == connectionEpoch {
        isUpdatingGlobalBandwidth = false
      }
    }

    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration

    do {
      let sessionUpdate = sanitized
      try await withBoundClient(for: epoch) { client in
        try await client.setSession(sessionUpdate)
      }
      guard epoch == connectionEpoch else { return false }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }
      showNotice(
        successMessage ?? L10n.string("Updated global bandwidth limits"),
        style: .success
      )
      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update bandwidth limits: %@", detail), style: .error)
      return false
    }
  }

  @discardableResult
  func updateDaemonSettings(_ update: SessionUpdate, successMessage: String? = nil) async -> Bool {
    guard connectionState.isConnected else { return false }

    // Preserve PT Safe Mode invariant: daemon panel updates never alter DHT/PEX/LPD flags.
    var sanitized = update
    sanitized.dhtEnabled = nil
    sanitized.pexEnabled = nil
    sanitized.lpdEnabled = nil

    do {
      try TransmissionRPCClient.validateSessionUpdate(sanitized)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Failed to update daemon settings: %@", detail), style: .error)
      return false
    }

    if let downloadDir = sanitized.downloadDir {
      sanitized.downloadDir = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let incompleteDir = sanitized.incompleteDir {
      sanitized.incompleteDir = incompleteDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch), connectionState.isConnected else {
      return false
    }
    let previousPeerPort = sessionConfig?.peerPort
    let previousPortForwarding = sessionConfig?.portForwardingEnabled
    isUpdatingDaemonSettings = true
    defer {
      if epoch == connectionEpoch {
        isUpdatingDaemonSettings = false
      }
    }

    sessionConfigGeneration += 1
    let mutationGen = sessionConfigGeneration

    do {
      let sessionUpdate = sanitized
      try await withBoundClient(for: epoch) { client in
        try await client.setSession(sessionUpdate)
      }
      guard epoch == connectionEpoch else { return false }
      let verified = try await withBoundClient(for: epoch) { client in
        try await client.getSession()
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = verified
        publishWidgetSnapshotIfNeeded(forceImmediate: true)
      }

      if verified.peerPort != previousPeerPort
        || verified.portForwardingEnabled != previousPortForwarding
      {
        resetPortReachability()
        schedulePortReachabilityCheck()
      }

      showNotice(
        successMessage ?? L10n.string("Saved daemon & network settings"),
        style: .success
      )

      if ptSafeModeEnabled && !verified.isPTSafe {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true, requireConnected: false)
      }

      return true
    } catch {
      guard epoch == connectionEpoch else { return false }
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Failed to update daemon settings: %@", detail), style: .error)
      return false
    }
  }

  // MARK: - Move Data, Per-Torrent Bandwidth & Queue Controls

  func moveTorrents(_ targets: [Torrent], to location: String, move: Bool) async throws {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("No torrents selected to move."))
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Destination path cannot be empty."))
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    if !move && !client.capabilities.supportsLocationChangeWithoutMove {
      throw TransmissionRPCError.invalidArgument(
        L10n.string(
          "qBittorrent always moves files on disk when changing location and does not support "
            + "metadata-only relinking."
        )
      )
    }
    try await withBoundClient(for: epoch) { client in
      try await client.setLocation(ids: uniqueTargets.map(\.id), location: trimmed, move: move)
    }
    guard epoch == connectionEpoch else { return }
    refreshGeneration += 1

    if uniqueTargets.count == 1, let first = uniqueTargets.first {
      let key = move ? "Moved %@ to %@" : "Updated location for %@ to %@"
      showNotice(L10n.format(key, first.name, trimmed), style: .success)
    } else {
      let key = move ? "Moved %lld torrents to %@" : "Updated location for %lld torrents to %@"
      showNotice(L10n.format(key, uniqueTargets.count, trimmed), style: .success)
    }
    await refresh(forceSessionFetch: false)
  }

  func updateTorrentBandwidth(
    for targets: [Torrent],
    update: TorrentBandwidthUpdate,
    successMessage: String? = nil,
    expectedProfileID: UUID? = nil,
    expectedEpoch: Int? = nil
  ) async {
    let epoch = connectionEpoch
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      )
    else { return }
    let capabilities = backendCapabilities
    let effectiveUpdate = TorrentBandwidthUpdate(
      downloadLimited: update.downloadLimited,
      downloadLimit: update.downloadLimit,
      uploadLimited: update.uploadLimited,
      uploadLimit: update.uploadLimit,
      honorsSessionLimits: capabilities.supportsHonorsSessionLimits
        ? update.honorsSessionLimits : nil,
      bandwidthPriority: capabilities.supportsTorrentBandwidthPriority
        ? update.bandwidthPriority : nil
    )
    let uniqueTargets = deduplicatedTorrents(targets).filter { torrentsByID[$0.id] != nil }
    guard !uniqueTargets.isEmpty, effectiveUpdate.hasAnyUpdate else { return }
    do {
      try TransmissionRPCClient.validateTorrentBandwidthUpdate(effectiveUpdate)
    } catch {
      recordRPCError(error)
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(L10n.format("Could not update torrent bandwidth: %@", detail), style: .error)
      return
    }

    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard
      matchesOriginatingContext(
        expectedProfileID: expectedProfileID,
        expectedEpoch: expectedEpoch,
        epoch: epoch
      )
    else { return }
    let eligibleTargets = uniqueTargets.filter {
      torrentsByID[$0.id] != nil && !inFlightActionKeys.contains(.bandwidth($0.id))
    }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)
    let keys = ids.map { InFlightActionKey.bandwidth($0) }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    var snapshotsByID: [TorrentID: Torrent] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    for target in eligibleTargets {
      let current = torrentsByID[target.id] ?? target
      snapshotsByID[current.id] = current
      var overlay = activeOptimisticTorrentOverlays[current.id] ?? OptimisticTorrentOverlay()
      overlay.bandwidthUpdate = effectiveUpdate
      activeOptimisticTorrentOverlays[current.id] = overlay
      optimisticByID[current.id] = overlay.applying(to: current)
    }
    applyOptimisticTorrentUpdates(optimisticByID)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentBandwidth(ids: ids, update: effectiveUpdate)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearBandwidthOptimisticState(for: ids, keys: keys)
      if let successMessage {
        showNotice(successMessage, style: .success)
      } else if eligibleTargets.count == 1, let first = eligibleTargets.first {
        showNotice(L10n.format("Updated bandwidth settings for %@", first.name), style: .success)
      } else {
        showNotice(
          L10n.format("Updated bandwidth settings for %lld torrents", eligibleTargets.count),
          style: .success
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearBandwidthOptimisticState(for: ids, keys: keys)
      rollbackBandwidthFields(from: snapshotsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update torrent bandwidth: %@", detail), style: .error)
    }
  }

  func setBandwidthPriority(
    _ priority: TorrentBandwidthPriority,
    for targets: [Torrent]
  ) async {
    guard backendCapabilities.supportsTorrentBandwidthPriority else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let message: String
    if uniqueTargets.count == 1, let first = uniqueTargets.first {
      message = L10n.format("Set priority to %@ for %@", priority.label, first.name)
    } else {
      message = L10n.format(
        "Set priority to %@ for %lld torrents",
        priority.label,
        uniqueTargets.count
      )
    }
    await updateTorrentBandwidth(
      for: uniqueTargets,
      update: TorrentBandwidthUpdate(bandwidthPriority: priority),
      successMessage: message
    )
  }

  func moveTorrentsInQueue(_ targets: [Torrent], action: TorrentQueueAction) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    guard !inFlightActionKeys.contains(.queueAll) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let eligibleTargets = uniqueTargets.filter { !inFlightActionKeys.contains(.queue($0.id)) }
    guard !eligibleTargets.isEmpty else { return }
    let ids = eligibleTargets.map(\.id)

    let targetIDSet = Set(ids)
    let newPositions = TorrentQueueOrderPlanner.reorderedQueuePositions(
      torrents: torrents,
      targetIDs: targetIDSet,
      action: action
    )
    var oldPositionsByID: [TorrentID: Int] = [:]
    var optimisticByID: [TorrentID: Torrent] = [:]
    for torrent in torrents {
      guard let nextPos = newPositions[torrent.id], nextPos != torrent.queuePosition else {
        continue
      }
      oldPositionsByID[torrent.id] = torrent.queuePosition
      var overlay = activeOptimisticTorrentOverlays[torrent.id] ?? OptimisticTorrentOverlay()
      overlay.queuePosition = nextPos
      activeOptimisticTorrentOverlays[torrent.id] = overlay
      optimisticByID[torrent.id] = torrent.updatingOptimisticFields(queuePosition: nextPos)
    }
    let affectedIDs = Array(oldPositionsByID.keys)
    let lockedIDs = Array(Set(affectedIDs + ids))
    let keys = [InFlightActionKey.queueAll] + lockedIDs.map { InFlightActionKey.queue($0) }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()
    applyOptimisticTorrentUpdates(optimisticByID)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.moveTorrentQueue(ids: ids, action: action)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearQueueOptimisticState(for: affectedIDs, keys: keys)
      if eligibleTargets.count == 1, let first = eligibleTargets.first {
        showNotice(L10n.format("Moved %@ %@", first.name, action.noticePhrase), style: .info)
      } else {
        showNotice(
          L10n.format("Moved %lld torrents %@", eligibleTargets.count, action.noticePhrase),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      clearQueueOptimisticState(for: affectedIDs, keys: keys)
      rollbackQueuePositions(oldPositionsByID)
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      showNotice(L10n.format("Could not update queue order: %@", detail), style: .error)
    }
  }

  func verifyTorrent(_ torrent: Torrent) async {
    await verifyTorrents([torrent])
  }

  func verifyTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.verifyTorrents(ids: uniqueTargets.map(\.id))
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        showNotice(L10n.format("Verifying local data for %@", first.name), style: .info)
      } else {
        showNotice(
          L10n.format("Verifying local data for %lld torrents", uniqueTargets.count),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(L10n.format("Verify failed: %@", redacted), style: .error)
    }
  }

  func reannounceTorrent(_ torrent: Torrent) async {
    await reannounceTorrents([torrent])
  }

  func reannounceTorrents(_ targets: [Torrent]) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.reannounceTorrents(ids: uniqueTargets.map(\.id))
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        showNotice(L10n.format("Reannounced %@ to tracker", first.name), style: .info)
      } else {
        showNotice(
          L10n.format("Reannounced %lld torrents to trackers", uniqueTargets.count),
          style: .info
        )
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(L10n.format("Reannounce failed: %@", redacted), style: .error)
    }
  }

  private func withSerializedLabelMutation(
    epoch: Int,
    body: () async -> Void
  ) async {
    if isLabelMutationInFlight {
      await withCheckedContinuation { continuation in
        labelMutationWaiters.append(continuation)
      }
    } else {
      isLabelMutationInFlight = true
    }
    defer {
      if !labelMutationWaiters.isEmpty {
        let next = labelMutationWaiters.removeFirst()
        next.resume()
      } else {
        isLabelMutationInFlight = false
      }
    }
    guard epoch == connectionEpoch else { return }
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    await body()
  }

  func addLabels(_ rawLabels: [String], to targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let normalized = TorrentLabelUtility.normalizeList(rawLabels)
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !normalized.isEmpty, !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performAddLabels(normalized, toIDs: targetIDs, epoch: epoch)
    }
  }

  private func performAddLabels(
    _ normalized: [String],
    toIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }

    let updates = groupedLabelUpdates(for: liveTargets) { torrent in
      TorrentLabelUtility.merging(existing: torrent.labels, adding: normalized)
    }
    guard !updates.isEmpty else {
      showNotice(L10n.string("Selected torrents already have those labels"), style: .info)
      return
    }

    let labelSummary = normalized.joined(separator: ", ")
    let successMessage =
      liveTargets.count == 1
      ? L10n.format("Added label %@ to %@", labelSummary, liveTargets[0].name)
      : L10n.format("Added label %@ to %lld torrents", labelSummary, liveTargets.count)
    await applyGroupedLabelUpdates(updates, successMessage: successMessage, epoch: epoch)
  }

  func removeLabel(_ label: String, from targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label) else { return }
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performRemoveLabel(normalized, fromIDs: targetIDs, epoch: epoch)
    }
  }

  private func performRemoveLabel(
    _ normalized: String,
    fromIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }

    let updates = groupedLabelUpdates(for: liveTargets) { torrent in
      TorrentLabelUtility.removing(normalized, from: torrent.labels)
    }
    guard !updates.isEmpty else { return }

    let successMessage =
      liveTargets.count == 1
      ? L10n.format("Removed label %@ from %@", normalized, liveTargets[0].name)
      : L10n.format("Removed label %@ from %lld torrents", normalized, liveTargets.count)
    await applyGroupedLabelUpdates(updates, successMessage: successMessage, epoch: epoch)
  }

  func toggleLabel(_ label: String, for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    guard let normalized = TorrentLabelUtility.normalizeSingleLabel(label) else { return }
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
      guard !liveTargets.isEmpty else { return }
      if labelMembership(normalized, in: liveTargets) == .all {
        await performRemoveLabel(normalized, fromIDs: liveTargets.map(\.id), epoch: epoch)
      } else {
        await performAddLabels([normalized], toIDs: liveTargets.map(\.id), epoch: epoch)
      }
    }
  }

  func setLabels(_ rawLabels: [String], for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let normalized = TorrentLabelUtility.normalizeList(rawLabels)
    let targetIDs = deduplicatedTorrents(targets).map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      await performSetLabels(normalized, forIDs: targetIDs, epoch: epoch)
    }
  }

  private func performSetLabels(
    _ normalized: [String],
    forIDs targetIDs: [TorrentID],
    epoch: Int
  ) async {
    let liveTargets = targetIDs.compactMap { torrentsByID[$0] }
    guard !liveTargets.isEmpty else { return }
    let ids = liveTargets.map(\.id)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setTorrentLabels(ids: ids, labels: normalized)
      }
      guard epoch == connectionEpoch else { return }
      applyCommittedLabelsOptimistically(normalized, toIDs: ids)
      refreshGeneration += 1
      if normalized.isEmpty {
        if liveTargets.count == 1 {
          showNotice(L10n.format("Cleared labels on %@", liveTargets[0].name), style: .info)
        } else {
          showNotice(
            L10n.format("Cleared labels on %lld torrents", liveTargets.count),
            style: .info
          )
        }
      } else if liveTargets.count == 1 {
        showNotice(L10n.format("Updated labels for %@", liveTargets[0].name), style: .success)
      } else {
        showNotice(
          L10n.format("Updated labels for %lld torrents", liveTargets.count),
          style: .success
        )
      }
      if labelMutationWaiters.isEmpty {
        await refresh(forceSessionFetch: false)
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update labels: %@", redacted),
        style: .error
      )
    }
  }

  func clearLabels(for targets: [Torrent]) async {
    guard ensureLabelsSupported() else { return }
    let targetIDs = deduplicatedTorrents(targets).filter { !$0.labels.isEmpty }.map(\.id)
    guard !targetIDs.isEmpty else { return }
    let epoch = connectionEpoch
    await withSerializedLabelMutation(epoch: epoch) {
      let liveWithLabels = targetIDs.compactMap { torrentsByID[$0] }.filter { !$0.labels.isEmpty }
      guard !liveWithLabels.isEmpty else { return }
      await performSetLabels([], forIDs: liveWithLabels.map(\.id), epoch: epoch)
    }
  }

  func requestRemoveTorrent(_ torrent: Torrent) {
    requestRemoveTorrents([torrent])
  }

  func requestRemoveTorrents(_ targets: [Torrent]) {
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let requiresWarning = uniqueTargets.contains {
      hitAndRunEvaluation(for: $0).requiresRemovalWarning
    }
    if confirmBeforeDelete || requiresWarning {
      let request = PendingRemovalRequest(torrentIDs: uniqueTargets.map(\.id))
      if !isMainWindowOpen {
        pendingMainWindowSheet = .removal(request)
        requestMainWindowFocus()
        return
      }
      guard !isAnyModalSheetPresented || pendingRemoval != nil else { return }
      pendingRemoval = request
      requestMainWindowFocus()
    } else {
      Task { await removeTorrents(uniqueTargets, deleteLocalData: false) }
    }
  }

  private func presentPauseConfirmation(_ confirmation: PendingPauseConfirmation) {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .pauseConfirmation(confirmation)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || pendingPauseConfirmation != nil else { return }
    pendingPauseConfirmation = confirmation
    requestMainWindowFocus()
  }

  func removeTorrent(_ torrent: Torrent, deleteLocalData: Bool) async {
    await removeTorrents([torrent], deleteLocalData: deleteLocalData)
  }

  func removeTorrents(
    _ targets: [Torrent],
    deleteLocalData: Bool,
    verifiedKey: RemovalSafetyKey? = nil
  ) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    // File-list probes only cover known IDs. Another client may have added a
    // cross-seed since the last poll, so require a full inventory before deletion.
    if let verifiedKey, deleteLocalData {
      guard verifiedKey == removalSafetyKey(for: verifiedKey.request),
        targets.map(\.id) == verifiedKey.request.torrentIDs,
        await performRefresh(forceSessionFetch: false, forceFullSync: true, isManual: false),
        verifiedKey == removalSafetyKey(for: verifiedKey.request)
      else {
        showNotice(
          L10n.string("Cross-Seed Verification Incomplete — Local Deletion Disabled"),
          style: .warning
        )
        return
      }
    }
    // Activity and cleanup criteria can change without changing the file safety key.
    // Revalidate after the daemon refresh and before sending either kind of removal.
    if let verifiedKey, let requestEpoch = verifiedKey.request.reclaimConnectionEpoch {
      guard requestEpoch == connectionEpoch,
        targets.map(\.id) == verifiedKey.request.torrentIDs,
        await canConfirmReclaimRemoval(verifiedKey.request),
        verifiedKey == removalSafetyKey(for: verifiedKey.request)
      else {
        showNotice(L10n.string("Torrent is no longer available."), style: .warning)
        return
      }
    }
    let uniqueTargets = deduplicatedTorrents(targets)
    guard !uniqueTargets.isEmpty else { return }
    let ids = uniqueTargets.map(\.id)
    let idSet = Set(ids)

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.removeTorrents(ids: ids, deleteLocalData: deleteLocalData)
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      torrents.removeAll { idSet.contains($0.id) }
      notificationTracker.removeTorrents(uniqueTargets)
      pushEventTracker.removeTorrents(uniqueTargets)
      selectedTorrentIDs.subtract(idSet)
      if let anchor = selectionAnchorID, idSet.contains(anchor) {
        selectionAnchorID =
          filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
      }
      if let focus = selectionFocusID, idSet.contains(focus) {
        selectionFocusID =
          filteredTorrents.first(where: { selectedTorrentIDs.contains($0.id) })?.id
      }
      if let scrollTarget = keyboardScrollTargetID, idSet.contains(scrollTarget) {
        setKeyboardScrollTarget(nil)
      }
      if uniqueTargets.count == 1, let first = uniqueTargets.first {
        let key = deleteLocalData ? "Removed %@ and local files" : "Removed %@"
        showNotice(L10n.format(key, first.name), style: .info)
      } else {
        let key =
          deleteLocalData ? "Removed %lld torrents and local files" : "Removed %lld torrents"
        showNotice(L10n.format(key, uniqueTargets.count), style: .info)
      }
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to remove torrent: %@", redacted),
        style: .error
      )
    }
  }

  func setFileWanted(torrentID: TorrentID, fileIndex: Int, wanted: Bool) async {
    await setFilesWanted(torrentID: torrentID, fileIndices: [fileIndex], wanted: wanted)
  }

  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueIndices = Array(Set(fileIndices.filter { $0 >= 0 })).sorted()
    let eligibleIndices = uniqueIndices.filter {
      !inFlightActionKeys.contains(.fileWanted(torrentID: torrentID, fileIndex: $0))
    }
    guard !eligibleIndices.isEmpty else { return }
    let keys = eligibleIndices.map {
      InFlightActionKey.fileWanted(torrentID: torrentID, fileIndex: $0)
    }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    let previousWantedByIndex = snapshotFileWanted(torrentID: torrentID, indices: eligibleIndices)
    var overlayMap = activeOptimisticFileWanted[torrentID] ?? [:]
    for index in eligibleIndices {
      overlayMap[index] = wanted
    }
    activeOptimisticFileWanted[torrentID] = overlayMap
    applyOptimisticFileStats(
      torrentID: torrentID,
      wantedUpdates: Dictionary(uniqueKeysWithValues: eligibleIndices.map { ($0, wanted) }),
      priorityUpdates: [:]
    )

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setFilesWanted(
          torrentID: torrentID,
          fileIndices: eligibleIndices,
          wanted: wanted
        )
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearFileWantedOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if selectedTorrentID == torrentID,
        isInspectorPresented || hasMatchingCachedFileStats(for: torrentID)
      {
        await refreshSelectedTorrentInspectorDetails(
          forcePiecesFetch: false,
          forceFileStatsFetch: true
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      clearFileWantedOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      applyOptimisticFileStats(
        torrentID: torrentID,
        wantedUpdates: previousWantedByIndex,
        priorityUpdates: [:]
      )
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update file selection: %@", redacted),
        style: .error
      )
    }
  }

  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async {
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }
    let uniqueIndices = Array(Set(fileIndices.filter { $0 >= 0 })).sorted()
    let eligibleIndices = uniqueIndices.filter {
      !inFlightActionKeys.contains(.filePriority(torrentID: torrentID, fileIndex: $0))
    }
    guard !eligibleIndices.isEmpty else { return }
    let keys = eligibleIndices.map {
      InFlightActionKey.filePriority(torrentID: torrentID, fileIndex: $0)
    }
    for key in keys {
      inFlightActionKeys.insert(key)
    }
    syncPendingActionTorrentIDs()

    let previousPriorityByIndex = snapshotFilePriority(
      torrentID: torrentID,
      indices: eligibleIndices
    )
    var overlayMap = activeOptimisticFilePriority[torrentID] ?? [:]
    for index in eligibleIndices {
      overlayMap[index] = priority.rawValue
    }
    activeOptimisticFilePriority[torrentID] = overlayMap
    applyOptimisticFileStats(
      torrentID: torrentID,
      wantedUpdates: [:],
      priorityUpdates: Dictionary(
        uniqueKeysWithValues: eligibleIndices.map { ($0, priority.rawValue) }
      )
    )

    do {
      try await withBoundClient(for: epoch) { client in
        try await client.setFilesPriority(
          torrentID: torrentID,
          fileIndices: eligibleIndices,
          priority: priority
        )
      }
      guard epoch == connectionEpoch else { return }
      refreshGeneration += 1
      clearFilePriorityOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      await refresh(forceSessionFetch: false)
      guard epoch == connectionEpoch else { return }
      if selectedTorrentID == torrentID,
        isInspectorPresented || hasMatchingCachedFileStats(for: torrentID)
      {
        await refreshSelectedTorrentInspectorDetails(
          forcePiecesFetch: false,
          forceFileStatsFetch: true
        )
      }
    } catch {
      guard epoch == connectionEpoch else { return }
      clearFilePriorityOptimisticState(torrentID: torrentID, indices: eligibleIndices, keys: keys)
      applyOptimisticFileStats(
        torrentID: torrentID,
        wantedUpdates: [:],
        priorityUpdates: previousPriorityByIndex
      )
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Could not update file priority: %@", redacted),
        style: .error
      )
    }
  }

  private func prepareTorrentAdd(epoch: Int, paused: Bool, showSafetyWarning: Bool) async throws {
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }
    guard !paused, ptSafeModeEnabled else { return }
    let isSafe = await verifyOrEnforcePTSafeModeForActiveTransfer(epoch: epoch)
    guard epoch == connectionEpoch else { throw TransmissionRPCError.profileChanged }
    guard isSafe else {
      let error = PTSafeModeGuardError.blockedAdd(
        unsafeProtocols: sessionConfig?.unsafeProtocols ?? []
      )
      // RSS checks for revoked rules and disconnects before reporting the failure.
      if showSafetyWarning {
        showNotice(error.errorDescription ?? error.localizedDescription, style: .warning)
      }
      throw error
    }
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String] = [],
    filesUnwanted: [Int] = [],
    refreshAfterAdd: Bool = true,
    showSafetyWarning: Bool = true,
    canSubmit: TorrentAddCheck? = nil,
    isCurrent: () -> Bool = { true }
  ) async throws -> AddTorrentResult {
    let epoch = connectionEpoch
    try await prepareTorrentAdd(epoch: epoch, paused: paused, showSafetyWarning: showSafetyWarning)
    let normalizedLabels = supportsLabels ? TorrentLabelUtility.normalizeList(labels) : []
    let addLabels = supportsLabelsOnAdd ? normalizedLabels : []
    guard isCurrent() else { throw CancellationError() }
    let result = try await withBoundClient(for: epoch) { client in
      try await client.addTorrent(
        metainfoBase64: metainfoBase64,
        downloadDir: downloadDir,
        paused: paused,
        labels: addLabels,
        filesUnwanted: filesUnwanted,
        canSubmit: canSubmit
      )
    }
    guard isCurrent() else { throw CancellationError() }
    await finalizeAddedTorrent(
      result,
      pendingLabels: supportsLabelsOnAdd ? [] : normalizedLabels,
      epoch: epoch,
      refreshAfterAdd: refreshAfterAdd,
      isCurrent: isCurrent
    )
    return result
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String] = [],
    refreshAfterAdd: Bool = true,
    showSafetyWarning: Bool = true,
    canSubmit: TorrentAddCheck? = nil,
    isCurrent: () -> Bool = { true }
  ) async throws -> AddTorrentResult {
    let epoch = connectionEpoch
    try await prepareTorrentAdd(epoch: epoch, paused: paused, showSafetyWarning: showSafetyWarning)
    let normalizedLabels = supportsLabels ? TorrentLabelUtility.normalizeList(labels) : []
    let addLabels = supportsLabelsOnAdd ? normalizedLabels : []
    guard isCurrent() else { throw CancellationError() }
    let result = try await withBoundClient(for: epoch) { client in
      try await client.addTorrent(
        filenameOrMagnet: filenameOrMagnet,
        downloadDir: downloadDir,
        paused: paused,
        labels: addLabels,
        canSubmit: canSubmit
      )
    }
    guard isCurrent() else { throw CancellationError() }
    await finalizeAddedTorrent(
      result,
      pendingLabels: supportsLabelsOnAdd ? [] : normalizedLabels,
      epoch: epoch,
      refreshAfterAdd: refreshAfterAdd,
      isCurrent: isCurrent
    )
    return result
  }

  private func finalizeAddedTorrent(
    _ result: AddTorrentResult,
    pendingLabels: [String],
    epoch: Int,
    refreshAfterAdd: Bool,
    isCurrent: () -> Bool
  ) async {
    guard epoch == connectionEpoch else { return }
    let displayName = SensitiveTextRedactor.redactSensitiveText(result.name)
    if result.isDuplicate {
      showNotice(L10n.format("Already in daemon: %@", displayName), style: .warning)
    } else if !pendingLabels.isEmpty {
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentLabels(ids: [result.id], labels: pendingLabels)
        }
        guard epoch == connectionEpoch, isCurrent() else { return }
        showNotice(L10n.format("Added %@", displayName), style: .success)
      } catch {
        guard epoch == connectionEpoch, isCurrent() else { return }
        if Self.isCancellationOrProfileChange(error) {
          return
        }
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
        showNotice(
          L10n.format("Added %@, but failed to assign labels: %@", displayName, detail),
          style: .warning
        )
      }
    } else {
      showNotice(L10n.format("Added %@", displayName), style: .success)
    }
    guard refreshAfterAdd, epoch == connectionEpoch else { return }
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
    guard epoch == connectionEpoch, isCurrent() else { return }
    selectSingleTorrent(result.id)
  }

  private func ensureLabelsSupported() -> Bool {
    guard supportsLabels else {
      showNotice(
        L10n.string("Torrent labels require Transmission 3.0+ (RPC v16+)"),
        style: .warning
      )
      return false
    }
    return true
  }

  private func deduplicatedTorrents(_ targets: [Torrent]) -> [Torrent] {
    var seen = Set<TorrentID>()
    var result: [Torrent] = []
    for torrent in targets where seen.insert(torrent.id).inserted {
      result.append(torrent)
    }
    return result
  }

  private func groupedLabelUpdates(
    for targets: [Torrent],
    transform: (Torrent) -> [String]
  ) -> [(labels: [String], ids: [TorrentID])] {
    var order: [[String]] = []
    var grouped: [[String]: [TorrentID]] = [:]
    for torrent in targets {
      let updated = transform(torrent)
      guard updated != torrent.labels else { continue }
      if grouped[updated] == nil {
        order.append(updated)
        grouped[updated] = [torrent.id]
      } else {
        grouped[updated]?.append(torrent.id)
      }
    }
    return order.compactMap { labels in
      guard let ids = grouped[labels], !ids.isEmpty else { return nil }
      return (labels: labels, ids: ids)
    }
  }

  private func applyCommittedLabelsOptimistically(_ labels: [String], toIDs ids: [TorrentID]) {
    var optimisticByID: [TorrentID: Torrent] = [:]
    for id in ids {
      if let live = torrentsByID[id] {
        optimisticByID[id] = live.updatingOptimisticFields(labels: labels)
      }
    }
    if !optimisticByID.isEmpty {
      applyOptimisticTorrentUpdates(optimisticByID)
    }
  }

  private func applyGroupedLabelUpdates(
    _ updates: [(labels: [String], ids: [TorrentID])],
    successMessage: String,
    epoch: Int
  ) async {
    var firstError: Error?
    var succeededGroups = 0
    var failedGroups = 0
    for group in updates {
      guard epoch == connectionEpoch else { return }
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.setTorrentLabels(ids: group.ids, labels: group.labels)
        }
        guard epoch == connectionEpoch else { return }
        applyCommittedLabelsOptimistically(group.labels, toIDs: group.ids)
        succeededGroups += 1
      } catch {
        guard epoch == connectionEpoch else { return }
        if Self.isCancellationOrProfileChange(error) {
          return
        }
        failedGroups += 1
        if firstError == nil {
          firstError = error
        }
      }
    }

    guard epoch == connectionEpoch else { return }
    if let firstError {
      let rawDetail =
        (firstError as? LocalizedError)?.errorDescription ?? firstError.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      if succeededGroups > 0 {
        showNotice(
          L10n.format(
            "Updated %lld/%lld label groups; %lld failed: %@",
            succeededGroups,
            updates.count,
            failedGroups,
            detail
          ),
          style: .warning
        )
      } else {
        showNotice(L10n.format("Could not update labels: %@", detail), style: .error)
      }
    } else {
      showNotice(successMessage, style: .success)
    }

    refreshGeneration += 1
    if labelMutationWaiters.isEmpty {
      await refresh(forceSessionFetch: false)
    }
  }

  // MARK: - Tracker Mutations

  func addTracker(announce: String, to torrent: Torrent) async throws {
    if let existing = torrentsByID[torrent.id],
      existing.stableIdentityKey != torrent.stableIdentityKey
    {
      let err = TransmissionRPCError.invalidArgument(L10n.string("Torrent is no longer available."))
      showNotice(err.localizedDescription, style: .error)
      throw err
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let plan = try TrackerListBuilder.planAdd(announce: announce, to: liveTorrent.trackerStats)
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }

    let preferTrackerList = supportsTrackerList
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
    } catch {
      if Self.isCancellationOrProfileChange(error) {
        throw error
      }
      if epoch == connectionEpoch {
        recordRPCError(error)
        let redacted = redactedTrackerError(error)
        let detail =
          (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        showNotice(SensitiveTextRedactor.redactSensitiveText(detail), style: .error)
        throw redacted
      }
      throw redactedTrackerError(error)
    }

    guard epoch == connectionEpoch else { return }
    let addedURL = plan.legacyUpdate.trackerAdd?.first ?? announce
    let redactedURL = SensitiveTextRedactor.redactTrackerURL(addedURL)
    showNotice(
      L10n.format("Added tracker (%@) to %@", redactedURL, liveTorrent.name),
      style: .success
    )
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
  }

  func replaceTracker(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    newAnnounce: String,
    in torrent: Torrent
  ) async throws {
    if let existing = torrentsByID[torrent.id] {
      guard existing.stableIdentityKey == torrent.stableIdentityKey else {
        let err = TransmissionRPCError.invalidArgument(
          L10n.string("Torrent is no longer available.")
        )
        showNotice(err.localizedDescription, style: .error)
        throw err
      }
    } else if expectedAnnounce != nil {
      let err = TransmissionRPCError.invalidArgument(
        L10n.string("Torrent is no longer available.")
      )
      showNotice(err.localizedDescription, style: .error)
      throw err
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let plan = try TrackerListBuilder.planReplace(
      trackerID: trackerID,
      expectedAnnounce: expectedAnnounce,
      newAnnounce: newAnnounce,
      in: liveTorrent.trackerStats
    )
    guard !plan.isNoOp else { return }
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      throw Task.isCancelled ? CancellationError() : TransmissionRPCError.profileChanged
    }

    let preferTrackerList = supportsTrackerList
    do {
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
    } catch {
      if Self.isCancellationOrProfileChange(error) {
        throw error
      }
      if epoch == connectionEpoch {
        recordRPCError(error)
        let redacted = redactedTrackerError(error)
        let detail =
          (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        showNotice(SensitiveTextRedactor.redactSensitiveText(detail), style: .error)
        throw redacted
      }
      throw redactedTrackerError(error)
    }

    guard epoch == connectionEpoch else { return }
    let updatedURL = plan.legacyUpdate.trackerReplace?.first?.announce ?? newAnnounce
    let redactedURL = SensitiveTextRedactor.redactTrackerURL(updatedURL)
    showNotice(
      L10n.format("Updated tracker (%@) on %@", redactedURL, liveTorrent.name),
      style: .success
    )
    refreshGeneration += 1
    await refresh(forceSessionFetch: false)
  }

  func removeTracker(
    trackerID: Int,
    expectedAnnounce: String? = nil,
    from torrent: Torrent
  ) async {
    if let existing = torrentsByID[torrent.id] {
      guard existing.stableIdentityKey == torrent.stableIdentityKey else {
        showNotice(L10n.string("Torrent is no longer available."), style: .error)
        return
      }
    } else if expectedAnnounce != nil {
      showNotice(L10n.string("Torrent is no longer available."), style: .error)
      return
    }
    let liveTorrent = torrentsByID[torrent.id] ?? torrent
    let targetTracker = liveTorrent.trackerStats.first(where: { $0.id == trackerID })
    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else { return }

    let preferTrackerList = supportsTrackerList
    do {
      let plan = try TrackerListBuilder.planRemove(
        trackerID: trackerID,
        expectedAnnounce: expectedAnnounce,
        from: liveTorrent.trackerStats
      )
      try await withBoundClient(for: epoch) { client in
        try await client.updateTorrentTrackers(
          ids: [liveTorrent.id],
          trackerList: plan.trackerList,
          fallbackUpdate: plan.legacyUpdate,
          preferTrackerList: preferTrackerList
        )
      }
      guard epoch == connectionEpoch else { return }
      let redactedURL =
        targetTracker?.redactedAnnounceURL ?? targetTracker?.displayHost ?? L10n.string("Tracker")
      showNotice(
        L10n.format("Removed tracker (%@) from %@", redactedURL, liveTorrent.name),
        style: .success
      )
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    } catch {
      guard epoch == connectionEpoch else { return }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      recordRPCError(error)
      let redacted = redactedTrackerError(error)
      let detail = (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
      showNotice(
        L10n.format(
          "Could not remove tracker: %@", SensitiveTextRedactor.redactSensitiveText(detail)),
        style: .error
      )
    }
  }

  @discardableResult
  func applyBatchTrackerReplacement(
    _ preview: BatchTrackerReplacePreview
  ) async -> BatchTrackerReplaceOutcome {
    guard preview.canApply else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: 0,
        updatedTrackerCount: 0,
        failedTorrentCount: 0,
        firstErrorMessage: nil
      )
    }

    let epoch = connectionEpoch
    guard await syncClientProfileIfNeeded(for: epoch) else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: 0,
        updatedTrackerCount: 0,
        failedTorrentCount: 0,
        firstErrorMessage: nil
      )
    }
    var updatedTorrentCount = 0
    var updatedTrackerCount = 0
    var failedTorrentCount = 0
    var firstErrorMessage: String?

    func recordFailure(_ error: Error, torrentCount: Int) {
      failedTorrentCount += torrentCount
      recordRPCError(error)
      if firstErrorMessage == nil {
        let redacted = redactedTrackerError(error)
        let raw = (redacted as? LocalizedError)?.errorDescription ?? redacted.localizedDescription
        firstErrorMessage = SensitiveTextRedactor.redactSensitiveText(raw)
      }
    }

    func applySinglePlan(
      _ plan: BatchTrackerReplacePreview.TorrentPlan,
      preferTrackerList: Bool
    ) async -> Bool {
      guard epoch == connectionEpoch else { return false }
      do {
        try await withBoundClient(for: epoch) { client in
          try await client.updateTorrentTrackers(
            ids: [plan.torrentID],
            trackerList: plan.trackerList,
            fallbackUpdate: TorrentTrackerUpdate(trackerReplace: plan.replacements),
            preferTrackerList: preferTrackerList
          )
        }
        guard epoch == connectionEpoch else { return false }
        updatedTorrentCount += 1
        updatedTrackerCount += plan.replacements.count
      } catch {
        guard epoch == connectionEpoch else { return false }
        if Self.isCancellationOrProfileChange(error) {
          return false
        }
        recordFailure(error, torrentCount: 1)
      }
      return true
    }

    if supportsTrackerList {
      let groups = BatchTrackerReplacePlanner.groupedPlansByTrackerList(preview.torrentPlans)
      for group in groups {
        guard epoch == connectionEpoch else {
          return BatchTrackerReplaceOutcome(
            updatedTorrentCount: updatedTorrentCount,
            updatedTrackerCount: updatedTrackerCount,
            failedTorrentCount: failedTorrentCount,
            firstErrorMessage: firstErrorMessage
          )
        }
        if group.plans.count == 1 {
          guard await applySinglePlan(group.plans[0], preferTrackerList: true) else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          continue
        }

        do {
          try await withBoundClient(for: epoch) { client in
            try await client.setTorrentTrackers(
              ids: group.plans.map(\.torrentID),
              update: TorrentTrackerUpdate(trackerList: group.trackerList)
            )
          }
          guard epoch == connectionEpoch else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          updatedTorrentCount += group.plans.count
          updatedTrackerCount += group.plans.reduce(0) { $0 + $1.replacements.count }
        } catch let error as TransmissionRPCError {
          guard epoch == connectionEpoch else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          if case .rpcError = error {
            for plan in group.plans {
              guard await applySinglePlan(plan, preferTrackerList: true) else {
                return BatchTrackerReplaceOutcome(
                  updatedTorrentCount: updatedTorrentCount,
                  updatedTrackerCount: updatedTrackerCount,
                  failedTorrentCount: failedTorrentCount,
                  firstErrorMessage: firstErrorMessage
                )
              }
            }
          } else {
            recordFailure(error, torrentCount: group.plans.count)
          }
        } catch is TrackerURLValidationError {
          guard epoch == connectionEpoch else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          for plan in group.plans {
            guard await applySinglePlan(plan, preferTrackerList: false) else {
              return BatchTrackerReplaceOutcome(
                updatedTorrentCount: updatedTorrentCount,
                updatedTrackerCount: updatedTrackerCount,
                failedTorrentCount: failedTorrentCount,
                firstErrorMessage: firstErrorMessage
              )
            }
          }
        } catch {
          guard epoch == connectionEpoch else {
            return BatchTrackerReplaceOutcome(
              updatedTorrentCount: updatedTorrentCount,
              updatedTrackerCount: updatedTrackerCount,
              failedTorrentCount: failedTorrentCount,
              firstErrorMessage: firstErrorMessage
            )
          }
          recordFailure(error, torrentCount: group.plans.count)
        }
      }
    } else {
      for plan in preview.torrentPlans {
        guard await applySinglePlan(plan, preferTrackerList: false) else {
          return BatchTrackerReplaceOutcome(
            updatedTorrentCount: updatedTorrentCount,
            updatedTrackerCount: updatedTrackerCount,
            failedTorrentCount: failedTorrentCount,
            firstErrorMessage: firstErrorMessage
          )
        }
      }
    }

    guard epoch == connectionEpoch else {
      return BatchTrackerReplaceOutcome(
        updatedTorrentCount: updatedTorrentCount,
        updatedTrackerCount: updatedTrackerCount,
        failedTorrentCount: failedTorrentCount,
        firstErrorMessage: firstErrorMessage
      )
    }

    if failedTorrentCount == 0 && updatedTorrentCount > 0 {
      showNotice(
        L10n.format(
          "Updated %lld trackers across %lld torrents",
          updatedTrackerCount,
          updatedTorrentCount
        ),
        style: .success
      )
    } else if updatedTorrentCount > 0 && failedTorrentCount > 0 {
      showNotice(
        L10n.format(
          "Updated %lld of %lld torrents (%lld failed): %@",
          updatedTorrentCount,
          preview.torrentPlans.count,
          failedTorrentCount,
          firstErrorMessage ?? ""
        ),
        style: .warning
      )
    } else if let firstErrorMessage {
      showNotice(
        L10n.format("Failed to update trackers: %@", firstErrorMessage),
        style: .error
      )
    }

    if updatedTorrentCount > 0 {
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    }

    return BatchTrackerReplaceOutcome(
      updatedTorrentCount: updatedTorrentCount,
      updatedTrackerCount: updatedTrackerCount,
      failedTorrentCount: failedTorrentCount,
      firstErrorMessage: firstErrorMessage
    )
  }

  private func redactedTrackerError(_ error: Error) -> Error {
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .rpcError(let result):
        return TransmissionRPCError.rpcError(
          result: SensitiveTextRedactor.redactSensitiveText(result)
        )
      case .httpError(let code, let message):
        return TransmissionRPCError.httpError(
          statusCode: code,
          message: message.map(SensitiveTextRedactor.redactSensitiveText)
        )
      case .networkError(let detail):
        return TransmissionRPCError.networkError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .invalidArgument(let detail):
        return TransmissionRPCError.invalidArgument(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .encodingError(let detail):
        return TransmissionRPCError.encodingError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .decodingError(let detail):
        return TransmissionRPCError.decodingError(
          SensitiveTextRedactor.redactSensitiveText(detail)
        )
      case .invalidURL, .unauthorized, .forbidden, .missingSessionID, .profileChanged:
        return rpcError
      }
    }
    return error
  }

  // MARK: - Drag & Drop / External Open / Watch Folder

  func openAddTorrentSheet(
    fileURL: URL? = nil,
    magnetURL: String? = nil,
    urlPrefill: AddTorrentURLPrefill? = nil,
    fromWatchFolder: Bool = false
  ) {
    if !isMainWindowOpen {
      if let fileURL {
        enqueueUniqueAddTorrentRequest(
          .torrentFile(url: fileURL.standardizedFileURL, fromWatchFolder: fromWatchFolder)
        )
      } else if let urlPrefill {
        enqueueUniqueAddTorrentRequest(.urlPrefill(urlPrefill))
      } else if let magnetURL, !magnetURL.isEmpty {
        enqueueUniqueAddTorrentRequest(.magnet(magnetURL))
      } else {
        pendingMainWindowSheet = .addTorrent
      }
      requestMainWindowFocus()
      return
    }

    if isAnyModalSheetPresented && !isAddTorrentSheetPresented {
      if let fileURL {
        enqueueUniqueAddTorrentRequest(
          .torrentFile(url: fileURL.standardizedFileURL, fromWatchFolder: fromWatchFolder)
        )
      } else if let urlPrefill {
        enqueueUniqueAddTorrentRequest(.urlPrefill(urlPrefill))
      } else if let magnetURL, !magnetURL.isEmpty {
        enqueueUniqueAddTorrentRequest(.magnet(magnetURL))
      }
      return
    }

    pendingTorrentFromWatchFolder = fromWatchFolder
    pendingTorrentFileURL = fileURL
    pendingAddTorrentPrefill = urlPrefill
    pendingMagnetURL = urlPrefill?.sourceURL ?? magnetURL
    isAddTorrentSheetPresented = true
    requestMainWindowFocus()
  }

  func finishWatchFolderSheetAdd(for sourceURL: URL?, fromWatchFolder: Bool) {
    guard fromWatchFolder,
      watchFolderSettings.moveToTrashAfterImport,
      let sourceURL
    else {
      return
    }
    Task { @MainActor [weak self] in
      await self?.moveWatchedTorrentToTrashOffMainActor(sourceURL)
    }
  }

  func handleAddTorrentSheetDismissed() {
    guard !isAddTorrentSheetPresented else { return }
    pendingTorrentFileURL = nil
    pendingMagnetURL = nil
    pendingAddTorrentPrefill = nil
    pendingTorrentFromWatchFolder = false
    flushPendingMainWindowSheetIfNeeded()
  }

  func reconcileWatchFolderMonitor(forceRestart: Bool = false) {
    guard isInteractiveSessionActive else { return }
    guard watchFolderSettings.isEnabled else {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .inactive
      queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      pendingWatchImports.removeAll()
      return
    }

    guard let folderURL = watchFolderSettings.resolvedFolderURL else {
      watchFolderGeneration += 1
      watchFolderMonitor.stop()
      lastConfiguredWatchFolderPath = nil
      watchFolderStatus = .unavailable(
        L10n.string("Choose a folder to watch for .torrent files.")
      )
      pendingWatchImports.removeAll()
      return
    }

    if !forceRestart,
      lastConfiguredWatchFolderPath == folderURL.path,
      watchFolderStatus.isWatching
    {
      if watchFolderSettings.importMode == .autoAdd {
        queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
      } else {
        pendingWatchImports.removeAll()
      }
      return
    }

    watchFolderGeneration += 1
    let generation = watchFolderGeneration
    lastConfiguredWatchFolderPath = folderURL.path
    queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
    pendingWatchImports.removeAll()

    watchFolderMonitor.startAsync(
      directoryURL: folderURL,
      onDiscovered: { [weak self] files in
        Task { @MainActor [weak self] in
          guard let self, self.watchFolderGeneration == generation else { return }
          await self.handleWatchFolderDiscovered(files: files)
        }
      },
      onStatusChange: { [weak self] newStatus in
        Task { @MainActor [weak self] in
          guard let self, self.watchFolderGeneration == generation else { return }
          self.watchFolderStatus = newStatus
        }
      }
    )
  }

  func stopWatchFolderMonitor() {
    watchFolderGeneration += 1
    watchFolderMonitor.stop()
    lastConfiguredWatchFolderPath = nil
    watchFolderStatus = .inactive
    queuedAddTorrentRequests.removeAll { $0.isFromWatchFolder }
    pendingWatchImports.removeAll()
  }

  func handleWatchFolderDiscovered(files: [WatchFolderMonitor.ScannedTorrentFile]) async {
    guard watchFolderSettings.isEnabled, !files.isEmpty else { return }

    switch watchFolderSettings.importMode {
    case .openAddSheet:
      enqueueTorrentFileURLs(files.map(\.url), fromWatchFolder: true)

    case .autoAdd:
      // Bind the entire discovery batch before the first suspension. A repeat event
      // for a pending file must never transfer ownership to another profile.
      let profile = selectedProfile
      let epoch = connectionEpoch
      for file in files {
        if let index = pendingWatchImports.firstIndex(where: { $0.url.path == file.path }) {
          guard pendingWatchImports[index].signature != file.signature else { continue }
          pendingWatchImports.remove(at: index)
        }
        pendingWatchImports.append(PendingWatchImport(file: file, profile: profile))
      }
      if connectionState.isConnected && !isDaemonVerifiedPTSafeForAutoAdd {
        await enforcePTSafeModeIfNeeded(announceIfChanged: true)
      }
      guard epoch == connectionEpoch, !Task.isCancelled else { return }
      guard connectionState.isConnected, isDaemonVerifiedPTSafeForAutoAdd else {
        guard let pending = pendingWatchImports.last(where: { $0.matches(profile) }) else { return }
        let name = pending.url.lastPathComponent
        showNotice(
          connectionState.isConnected
            ? L10n.format("Watch folder held %@ until PT Safe Mode is verified", name)
            : L10n.format("Watch folder queued %@ until daemon connects", name),
          style: .warning
        )
        return
      }
      await flushPendingAutoAddTorrentsIfNeeded()
    }
  }

  func presentNextQueuedWatchFolderTorrentIfNeeded() {
    presentNextQueuedAddTorrentIfNeeded()
  }

  func presentNextQueuedAddTorrentIfNeeded() {
    guard !isAnyModalSheetPresented else { return }
    guard !queuedAddTorrentRequests.isEmpty else { return }
    guard isMainWindowOpen else {
      requestMainWindowFocus()
      return
    }

    while !queuedAddTorrentRequests.isEmpty {
      let nextRequest = queuedAddTorrentRequests.removeFirst()
      switch nextRequest {
      case .torrentFile(let nextURL, let fromWatchFolder):
        guard FileManager.default.fileExists(atPath: nextURL.path) else { continue }
        openAddTorrentSheet(fileURL: nextURL, fromWatchFolder: fromWatchFolder)
        return
      case .magnet(let magnetURL):
        openAddTorrentSheet(magnetURL: magnetURL)
        return
      case .urlPrefill(let prefill):
        openAddTorrentSheet(urlPrefill: prefill)
        return
      }
    }
  }

  private func isDuplicateQueuedRequest(_ request: QueuedAddTorrentSource) -> Bool {
    switch request {
    case .torrentFile(let url, _):
      let path = url.standardizedFileURL.path
      if isAddTorrentSheetPresented, pendingTorrentFileURL?.standardizedFileURL.path == path {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .torrentFile(let existingURL, _) = entry {
          return existingURL.standardizedFileURL.path == path
        }
        return false
      }
    case .magnet(let magnetURL):
      if isAddTorrentSheetPresented, pendingMagnetURL == magnetURL {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .magnet(let existingMagnet) = entry {
          return existingMagnet == magnetURL
        }
        return false
      }
    case .urlPrefill(let prefill):
      if isAddTorrentSheetPresented, pendingAddTorrentPrefill == prefill {
        return true
      }
      return queuedAddTorrentRequests.contains { entry in
        if case .urlPrefill(let existingPrefill) = entry {
          return existingPrefill == prefill
        }
        return false
      }
    }
  }

  private func enqueueUniqueAddTorrentRequest(_ request: QueuedAddTorrentSource) {
    guard !isDuplicateQueuedRequest(request) else { return }
    queuedAddTorrentRequests.append(request)
  }

  private func enqueueTorrentFileURLs(_ urls: [URL], fromWatchFolder: Bool) {
    var added: [URL] = []
    for url in urls {
      let standardized = url.standardizedFileURL
      let candidate = QueuedAddTorrentSource.torrentFile(
        url: standardized,
        fromWatchFolder: fromWatchFolder
      )
      guard !isDuplicateQueuedRequest(candidate) else { continue }
      queuedAddTorrentRequests.append(candidate)
      added.append(standardized)
    }
    guard !added.isEmpty else { return }

    if isMainWindowOpen,
      isAddTorrentSheetPresented,
      pendingTorrentFileURL == nil,
      pendingMagnetURL == nil,
      pendingAddTorrentPrefill == nil,
      queuedAddTorrentRequests.count == added.count,
      case .torrentFile(let firstURL, let firstFromWatchFolder) = queuedAddTorrentRequests.first
    {
      queuedAddTorrentRequests.removeFirst()
      openAddTorrentSheet(fileURL: firstURL, fromWatchFolder: firstFromWatchFolder)
      return
    }

    presentNextQueuedAddTorrentIfNeeded()
  }

  private var isDaemonVerifiedPTSafeForAutoAdd: Bool {
    !ptSafeModeEnabled || (sessionConfig?.isPTSafe == true)
  }

  private struct PendingWatchImport {
    let id = UUID()
    let url: URL
    let profileID: UUID
    let engine: EngineKind
    let endpoint: String
    let signature: WatchFolderMonitor.FileSignature
    var retries = 0

    init(file: WatchFolderMonitor.ScannedTorrentFile, profile: ServerProfile) {
      url = file.url
      signature = file.signature
      profileID = profile.id
      engine = profile.engine
      endpoint = profile.normalizedEndpointKey
    }

    func matches(_ profile: ServerProfile) -> Bool {
      profileID == profile.id && engine == profile.engine
        && endpoint == profile.normalizedEndpointKey
    }
  }

  private func discardInvalidWatchImports() {
    let count = pendingWatchImports.count
    pendingWatchImports.removeAll { pending in
      guard let profile = profilesByID[pending.profileID] else { return true }
      return !pending.matches(profile)
    }
    if pendingWatchImports.count < count {
      showNotice(
        L10n.string("Watch folder imports canceled after a server change. Files kept in place."),
        style: .warning
      )
    }
  }

  private func flushPendingAutoAddTorrentsIfNeeded() async {
    guard connectionState.isConnected,
      isDaemonVerifiedPTSafeForAutoAdd,
      !isFlushingPendingAutoAdds,
      !pendingWatchImports.isEmpty,
      watchFolderSettings.isEnabled,
      watchFolderSettings.importMode == .autoAdd
    else { return }

    let epoch = connectionEpoch
    let profile = selectedProfile
    isFlushingPendingAutoAdds = true
    defer { isFlushingPendingAutoAdds = false }

    // Keep entries in the queue until completion. Interrupted work and retries
    // retain their destination, and a refresh nested inside addTorrent cannot replay them.
    // Recheck the live queue after each await, but leave failures for the next flush.
    var attempted = Set<UUID>()
    while let pending = pendingWatchImports.first(where: {
      $0.matches(profile) && !attempted.contains($0.id)
    }) {
      attempted.insert(pending.id)
      guard !Task.isCancelled, epoch == connectionEpoch,
        connectionState.isConnected, isDaemonVerifiedPTSafeForAutoAdd
      else { break }
      await autoImportWatchedTorrent(pending, epoch: epoch)
    }
  }

  private func autoImportWatchedTorrent(_ pending: PendingWatchImport, epoch: Int) async {
    func isCurrent() -> Bool {
      !Task.isCancelled && epoch == connectionEpoch && pending.matches(selectedProfile)
        && watchFolderSettings.isEnabled && watchFolderSettings.importMode == .autoAdd
        && pendingWatchImports.contains { $0.id == pending.id }
    }

    guard isCurrent() else { return }
    let standardized = pending.url
    let metadata: TorrentFileMetadata
    do {
      let parsed = try await Task.detached(priority: .utility) { () -> TorrentFileMetadata? in
        guard WatchFolderMonitor.statRegularFileSignature(at: standardized) == pending.signature
        else { return nil }
        let result = try TorrentFileParser.parse(url: standardized)
        guard WatchFolderMonitor.statRegularFileSignature(at: standardized) == pending.signature
        else { return nil }
        return result
      }.value
      guard let parsed else {
        pendingWatchImports.removeAll { $0.id == pending.id }
        return
      }
      metadata = parsed
    } catch {
      guard isCurrent() else { return }
      pendingWatchImports.removeAll { $0.id == pending.id }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      showNotice(
        L10n.format(
          "Watch folder failed to import %@: %@",
          standardized.lastPathComponent,
          detail
        ),
        style: .error
      )
      return
    }
    guard isCurrent(), connectionState.isConnected, isDaemonVerifiedPTSafeForAutoAdd
    else { return }

    var blockedBySafeMode = false
    let canSubmit: TorrentAddCheck = { @MainActor in
      guard isCurrent(), self.connectionState.isConnected else {
        blockedBySafeMode = false
        return false
      }
      guard self.isDaemonVerifiedPTSafeForAutoAdd else {
        blockedBySafeMode = true
        return false
      }
      blockedBySafeMode = false
      return true
    }

    do {
      let targetDir =
        watchFolderSettings.trimmedAutoAddDownloadDir(for: selectedProfile)
        ?? sessionConfig?.downloadDir
      _ = try await addTorrent(
        metainfoBase64: metadata.metainfoBase64,
        downloadDir: targetDir,
        paused: watchFolderSettings.autoAddPaused,
        labels: [],
        showSafetyWarning: false,
        canSubmit: canSubmit,
        isCurrent: isCurrent
      )
      guard isCurrent() else { return }
      pendingWatchImports.removeAll { $0.id == pending.id }
      if watchFolderSettings.moveToTrashAfterImport {
        await moveWatchedTorrentToTrashOffMainActor(standardized, expected: pending.signature)
      }
    } catch {
      guard isCurrent() else { return }
      if error is PTSafeModeGuardError || (error is CancellationError && blockedBySafeMode) {
        showNotice(
          L10n.format(
            "Watch folder held %@ until PT Safe Mode is verified",
            standardized.lastPathComponent
          ),
          style: .warning
        )
        return
      }
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      if Self.isTransientWatchFolderError(error), pending.retries < 3,
        let index = pendingWatchImports.firstIndex(where: { $0.id == pending.id })
      {
        pendingWatchImports[index].retries += 1
        showNotice(
          L10n.format(
            "Watch folder will retry %@: %@",
            standardized.lastPathComponent,
            detail
          ),
          style: .warning
        )
        return
      }
      pendingWatchImports.removeAll { $0.id == pending.id }
      showNotice(
        L10n.format(
          "Watch folder failed to import %@: %@",
          standardized.lastPathComponent,
          detail
        ),
        style: .error
      )
    }
  }

  private static func isTransientWatchFolderError(_ error: Error) -> Bool {
    if let rpcError = error as? TransmissionRPCError {
      switch rpcError {
      case .networkError, .missingSessionID:
        return true
      case .httpError(let statusCode, _):
        return statusCode == 408 || statusCode == 409 || statusCode == 429 || statusCode >= 500
      case .invalidURL, .invalidArgument, .unauthorized, .forbidden, .rpcError, .encodingError,
        .decodingError, .profileChanged:
        return false
      }
    }
    return (error as NSError).domain == NSURLErrorDomain
  }

  private func moveWatchedTorrentToTrashOffMainActor(
    _ url: URL, expected: WatchFolderMonitor.FileSignature? = nil
  ) async {
    let trashHandler = trashFileHandler
    let trashError: Error? = await Task.detached(priority: .utility) {
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      if let expected, WatchFolderMonitor.statRegularFileSignature(at: url) != expected {
        return nil
      }
      do {
        try trashHandler(url)
        return nil
      } catch {
        return error
      }
    }.value

    if let trashError {
      showNotice(
        L10n.format(
          "Imported torrent, but could not move %@ to Trash: %@",
          url.lastPathComponent,
          trashError.localizedDescription
        ),
        style: .warning
      )
    }
  }

  // MARK: - macOS Notifications

  func refreshNotificationAuthorizationState() async {
    notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
  }

  @discardableResult
  func requestNotificationAuthorization() async -> Bool {
    do {
      let granted = try await notificationDeliverer.requestAuthorization()
      notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
      return granted
    } catch {
      notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
      showNotice(
        L10n.format("Could not request notification permission: %@", error.localizedDescription),
        style: .warning
      )
      return false
    }
  }

  private func deliverNotifications(_ payloads: [AppNotificationPayload]) async {
    for payload in payloads {
      do {
        try await notificationDeliverer.deliver(payload)
      } catch {
        showNotice(
          L10n.format("Could not deliver macOS notification: %@", error.localizedDescription),
          style: .warning
        )
      }
    }
  }

  private func cancelActivePushDispatchTasks() {
    for task in activePushDispatchTasks.values {
      task.cancel()
    }
    activePushDispatchTasks.removeAll()
  }

  private func enqueuePushEvents(_ events: [PushNotificationEvent]) {
    guard !events.isEmpty, pushNotificationSettings.hasActiveDeliveryTarget else { return }
    let settingsSnapshot = pushNotificationSettings
    let taskID = UUID()
    let task = Task { [weak self] in
      guard let self else { return }
      let results = await self.pushDispatcher.dispatch(events, settings: settingsSnapshot)
      await MainActor.run {
        self.activePushDispatchTasks.removeValue(forKey: taskID)
        guard !Task.isCancelled else { return }
        if let firstFailure = results.first(where: { !$0.succeeded }) {
          self.lastPushDeliveryError = firstFailure.message
        } else if results.contains(where: \.succeeded) {
          self.lastPushDeliveryError = nil
        }
        for result in results {
          self.pushTestResultsByChannelID[result.channelID] = result
        }
      }
    }
    activePushDispatchTasks[taskID] = task
  }

  func waitForPendingPushDeliveriesForTesting() async {
    if let diskTask = diskSpaceCheckTask {
      await diskTask.value
    }
    let tasks = Array(activePushDispatchTasks.values)
    for task in tasks {
      await task.value
    }
  }

  func loadPushChannelSecrets(for channelID: UUID) throws -> PushChannelSecrets {
    guard let rawJSON = try pushSecretStore.loadSecret(forKey: channelID.uuidString),
      let data = rawJSON.data(using: .utf8)
    else {
      return PushChannelSecrets()
    }
    return try JSONDecoder().decode(PushChannelSecrets.self, from: data)
  }

  func savePushChannel(_ config: PushChannelConfig, secrets: PushChannelSecrets) throws {
    let encodedData = try JSONEncoder().encode(secrets)
    guard let encodedString = String(data: encodedData, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    try pushSecretStore.saveSecret(encodedString, forKey: config.id.uuidString)

    var nextSettings = pushNotificationSettings
    if let existingIndex = nextSettings.channels.firstIndex(where: { $0.id == config.id }) {
      nextSettings.channels[existingIndex] = config
    } else {
      nextSettings.channels.append(config)
    }
    pushNotificationSettings = nextSettings
  }

  func deletePushChannel(id: UUID) throws {
    try pushSecretStore.deleteSecret(forKey: id.uuidString)
    var nextSettings = pushNotificationSettings
    nextSettings.channels.removeAll { $0.id == id }
    pushNotificationSettings = nextSettings
    pushTestResultsByChannelID.removeValue(forKey: id)
    pushTestingChannelIDs.remove(id)
  }

  func setPushChannelEnabled(_ isEnabled: Bool, id: UUID) {
    var nextSettings = pushNotificationSettings
    guard let index = nextSettings.channels.firstIndex(where: { $0.id == id }) else { return }
    nextSettings.channels[index].isEnabled = isEnabled
    pushNotificationSettings = nextSettings
  }

  @discardableResult
  func sendTestPushNotification(for channelID: UUID) async -> PushDeliveryResult {
    guard let config = pushNotificationSettings.channels.first(where: { $0.id == channelID })
    else {
      return PushDeliveryResult(
        channelID: channelID,
        channelName: "",
        provider: .genericWebhook,
        succeeded: false,
        message: L10n.string("Push channel not found."),
        timestamp: nowProvider()
      )
    }
    do {
      let secrets = try loadPushChannelSecrets(for: channelID)
      return await sendTestPushNotification(config: config, secrets: secrets)
    } catch {
      let result = PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription),
        timestamp: nowProvider()
      )
      pushTestResultsByChannelID[config.id] = result
      return result
    }
  }

  @discardableResult
  func sendTestPushNotification(
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) async -> PushDeliveryResult {
    pushTestingChannelIDs.insert(config.id)
    defer { pushTestingChannelIDs.remove(config.id) }
    let result = await pushDispatcher.sendTestNotification(
      config: config,
      secrets: secrets,
      serverName: selectedProfile.name,
      now: nowProvider()
    )
    pushTestResultsByChannelID[config.id] = result
    return result
  }

  @discardableResult
  func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
    let torrentURLs = urls.filter { $0.pathExtension.lowercased() == "torrent" }
    guard !torrentURLs.isEmpty else { return false }
    enqueueTorrentFileURLs(torrentURLs, fromWatchFolder: false)
    return true
  }

  func handleIncomingURL(_ url: URL) {
    handleIncomingURLs([url])
  }

  func handleIncomingURLs(_ urls: [URL]) {
    guard !urls.isEmpty else { return }

    let hadOpenAddSheet = isMainWindowOpen && isAddTorrentSheetPresented
    let hadEmptyQueue = queuedAddTorrentRequests.isEmpty
    var didHotSwapMagnet = false

    for url in urls {
      if url.scheme?.lowercased() == PurePTURLRouter.scheme {
        switch PurePTURLRouter.parse(url) {
        case .success(.openMainWindow):
          requestMainWindowFocus()

        case .success(.openErrors):
          requestMainWindowFocus()
          selectSidebarFilter(.status(.errors))

        case .success(.openStatus):
          requestMainWindowFocus()
          isFleetOverviewActive = false

        case .success(.openCreateTorrent):
          openCreateTorrentSheet()

        case .success(.openAddTorrent(let prefill)):
          let candidate = QueuedAddTorrentSource.urlPrefill(prefill)
          guard !isDuplicateQueuedRequest(candidate) else { continue }
          if hadOpenAddSheet, hadEmptyQueue, !didHotSwapMagnet {
            didHotSwapMagnet = true
            if pendingTorrentFromWatchFolder, let displacedFile = pendingTorrentFileURL {
              let displaced = QueuedAddTorrentSource.torrentFile(
                url: displacedFile.standardizedFileURL,
                fromWatchFolder: true
              )
              if !queuedAddTorrentRequests.contains(displaced) {
                queuedAddTorrentRequests.insert(displaced, at: 0)
              }
            }
            openAddTorrentSheet(urlPrefill: prefill)
          } else {
            queuedAddTorrentRequests.append(candidate)
          }

        case .failure(let error):
          let detail =
            (error as LocalizedError).errorDescription ?? error.localizedDescription
          showNotice(
            SensitiveTextRedactor.redactSensitiveText(detail),
            style: .warning
          )
        }
      } else if url.scheme?.lowercased() == "magnet" {
        let magnetString = url.absoluteString
        guard !magnetString.isEmpty else { continue }
        let candidate = QueuedAddTorrentSource.magnet(magnetString)
        guard !isDuplicateQueuedRequest(candidate) else { continue }

        if hadOpenAddSheet, hadEmptyQueue, !didHotSwapMagnet {
          didHotSwapMagnet = true
          if pendingTorrentFromWatchFolder, let displacedFile = pendingTorrentFileURL {
            let displaced = QueuedAddTorrentSource.torrentFile(
              url: displacedFile.standardizedFileURL,
              fromWatchFolder: true
            )
            if !queuedAddTorrentRequests.contains(displaced) {
              queuedAddTorrentRequests.insert(displaced, at: 0)
            }
          }
          openAddTorrentSheet(magnetURL: magnetString)
        } else {
          queuedAddTorrentRequests.append(candidate)
        }
      } else if url.isFileURL && url.pathExtension.lowercased() == "torrent" {
        let candidate = QueuedAddTorrentSource.torrentFile(
          url: url.standardizedFileURL,
          fromWatchFolder: false
        )
        guard !isDuplicateQueuedRequest(candidate) else { continue }
        if hadOpenAddSheet,
          hadEmptyQueue,
          !didHotSwapMagnet,
          pendingTorrentFileURL == nil,
          pendingMagnetURL == nil,
          pendingAddTorrentPrefill == nil,
          queuedAddTorrentRequests.isEmpty
        {
          openAddTorrentSheet(fileURL: url.standardizedFileURL, fromWatchFolder: false)
        } else {
          queuedAddTorrentRequests.append(candidate)
        }
      }
    }

    presentNextQueuedAddTorrentIfNeeded()
  }

  // MARK: - Local Daemon Helpers

  func checkLocalDaemonStatus() async {
    guard selectedProfile.isLocalTransmission else { return }
    localDaemonStatus = await DaemonManager.detectLocalDaemon()
  }

  func startLocalDaemonViaBrew() async {
    let epoch = connectionEpoch
    isStartingLocalDaemon = true
    defer { isStartingLocalDaemon = false }

    let result = await DaemonManager.startLocalServiceViaBrew()
    guard epoch == connectionEpoch else { return }
    if result.success {
      showNotice(L10n.string("Started local transmission-daemon via Homebrew"), style: .success)
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard epoch == connectionEpoch else { return }
      await checkLocalDaemonStatus()
      guard epoch == connectionEpoch else { return }
      await refresh(forceSessionFetch: true, forceFullSync: true)
    } else {
      showNotice(L10n.format("Could not start daemon: %@", result.output), style: .error)
    }
  }

  // MARK: - Local File Playback & Finder

  var isIINAInstalled: Bool {
    localFileOpener.isIINAInstalled
  }

  func resolveLocalBaseDirectory(for torrent: Torrent) -> URL? {
    LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: torrent.downloadDir,
      profile: selectedProfile
    )
  }

  func resolveTorrentRootLocation(for torrent: Torrent) -> (targetURL: URL?, baseDirectory: URL)? {
    LocalFilePathResolver.resolveTorrentRoot(torrent: torrent, profile: selectedProfile)
  }

  // MARK: - Deletion & Hardlink Safety

  private func currentRemovalSafetyFingerprint() -> RemovalSafetyKey.PayloadFingerprint {
    let revision = removalSafetyRevision
    if let cached = cachedRemovalSafetyFingerprint, cached.revision == revision {
      return cached.fingerprint
    }
    removalSafetyFingerprintRecomputeCountForTesting += 1
    let fingerprint = RemovalSafetyKey.PayloadFingerprint(torrents: untrackedTorrents)
    cachedRemovalSafetyFingerprint = (revision, fingerprint)
    return fingerprint
  }

  func removalSafetyKey(for request: PendingRemovalRequest) -> RemovalSafetyKey {
    let profile = selectedProfile
    // Track structural and H&R warning revisions without observing `torrents` on speed ticks.
    _ = payloadGroupingRevision
    _ = hitAndRunWarningRevision
    return RemovalSafetyKey(
      request: request,
      epoch: connectionEpoch,
      profileID: profile.id,
      engine: profile.engine,
      endpoint: profile.normalizedEndpointKey,
      isConnected: connectionState.isConnected,
      isLocal: profile.isLocal,
      mappings: profile.remotePathMappings,
      payloadFingerprint: currentRemovalSafetyFingerprint(),
      inspectorID: selectedTorrentFilesID,
      inspectorIdentityKey: selectedTorrentFilesIdentityKey,
      inspectorPaths: selectedTorrentFiles.map(\.name),
      requiresWarning: liveTorrents(for: request).contains {
        hitAndRunEvaluation(for: $0).requiresRemovalWarning
      }
    )
  }

  func removalReclaimEstimateKey(
    for groups: RemovalReclaimGroups,
    liveKey: RemovalReclaimGroupingKey
  ) -> RemovalReclaimEstimateKey? {
    _ = reclaimInputsRevision
    _ = removalSafetyRevision
    guard groups.key == liveKey else { return nil }
    var bytes: [Int64] = []
    bytes.reserveCapacity(groups.members.count)
    for member in groups.members {
      guard untrackedTorrents.indices.contains(member.index),
        untrackedTorrents[member.index].id == member.id
      else { return nil }
      bytes.append(max(0, untrackedTorrents[member.index].completedBytes))
    }
    return RemovalReclaimEstimateKey(groups: groups, completedBytes: bytes)
  }

  func mergedCollisionFiles(
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> [TorrentID: [TorrentFile]] {
    var mergedFiles = extraFilesByTorrentID
    if let cachedID = selectedTorrentFilesID,
      !selectedTorrentFiles.isEmpty,
      let selected = torrentsByID[cachedID], selected.files.isEmpty,
      selected.stableIdentityKey == selectedTorrentFilesIdentityKey,
      mergedFiles[cachedID] == nil
    {
      mergedFiles[cachedID] = selectedTorrentFiles
    }
    return mergedFiles
  }

  func crossSeedCollisions(
    for targets: [Torrent],
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) -> CrossSeedCollisionReport {
    PayloadCollisionDetector.detectCollisions(
      targets: targets,
      allTorrents: torrents,
      filesByTorrentID: mergedCollisionFiles(extraFilesByTorrentID: extraFilesByTorrentID)
    )
  }

  func detectCrossSeedCollisionsOffMainActor(
    for targets: [Torrent],
    extraFilesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) async -> CrossSeedCollisionReport? {
    let mergedFiles = mergedCollisionFiles(extraFilesByTorrentID: extraFilesByTorrentID)
    let allTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try PayloadCollisionDetector.detectCollisions(
        targets: targets,
        allTorrents: allTorrents,
        filesByTorrentID: mergedFiles,
        checkCancellation: Task.checkCancellation
      )
    }
    return await withTaskCancellationHandler {
      try? await work.value
    } onCancel: {
      work.cancel()
    }
  }

  func fetchCandidateFilesForCollisionCheck(targets: [Torrent]) async -> CollisionFileFetchResult {
    let epoch = connectionEpoch
    let snapshotTorrents = torrents
    let work = Task.detached(priority: .userInitiated) {
      try? PayloadCollisionDetector.selectCandidateIDsForFileInspection(
        targets: targets,
        allTorrents: snapshotTorrents,
        checkCancellation: { try Task.checkCancellation() }
      )
    }
    let selection = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    let candidateIDs = selection?.allIDs ?? []
    let truncatedSiblings = selection?.truncatedSiblings ?? false
    func result(
      _ status: CollisionFileFetchResult.Status,
      files: [TorrentID: [TorrentFile]] = [:]
    ) -> CollisionFileFetchResult {
      CollisionFileFetchResult(
        filesByTorrentID: files,
        status: status,
        requestedCandidateCount: candidateIDs.count,
        truncatedSiblings: truncatedSiblings
      )
    }
    guard !Task.isCancelled, epoch == connectionEpoch, let selection else {
      return result(.staleEpoch)
    }
    guard !selection.hasUninspectablePaths else { return result(.incomplete) }
    guard !candidateIDs.isEmpty else { return result(.skippedNoCandidates) }
    guard connectionState.isConnected else { return result(.disconnected) }
    guard await syncClientProfileIfNeeded(for: epoch) else { return result(.staleEpoch) }
    let chunkSize = 200
    var aggregated: [TorrentID: [TorrentFile]] = [:]
    do {
      for start in stride(from: 0, to: candidateIDs.count, by: chunkSize) {
        guard !Task.isCancelled, epoch == connectionEpoch else { return result(.staleEpoch) }
        guard connectionState.isConnected else { return result(.disconnected) }
        let chunk = Array(candidateIDs[start...].prefix(chunkSize))
        let fetched = try await client.getTorrentFileLists(ids: chunk)
        guard !Task.isCancelled, epoch == connectionEpoch else { return result(.staleEpoch) }
        guard connectionState.isConnected else { return result(.disconnected) }
        for id in chunk {
          let matchingTorrents = torrents.filter { $0.id == id }
          guard let files = fetched[id],
            !matchingTorrents.isEmpty,
            matchingTorrents.allSatisfy({
              PayloadCollisionDetector.canInspectFiles(files, downloadDir: $0.downloadDir)
            })
          else {
            return result(.incomplete, files: aggregated)
          }
          aggregated[id] = files
        }
      }
      return result(.succeeded, files: aggregated)
    } catch {
      if Task.isCancelled || epoch != connectionEpoch || Self.isCancellationOrProfileChange(error) {
        return result(.staleEpoch)
      }
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let detail = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.warning(
        "Failed to fetch candidate torrent files for collision check: \(detail, privacy: .public)"
      )
      return result(.failed(detail))
    }
  }

  func inspectHardlinks(
    for torrent: Torrent,
    files: [TorrentFile]? = nil
  ) async -> HardlinkInspectionSummary {
    let resolvedFiles: [TorrentFile]?
    if let files, !files.isEmpty {
      resolvedFiles = files
    } else if selectedTorrentFilesID == torrent.id,
      selectedTorrentFilesIdentityKey == torrent.stableIdentityKey,
      !selectedTorrentFiles.isEmpty
    {
      resolvedFiles = selectedTorrentFiles
    } else if !torrent.files.isEmpty {
      resolvedFiles = torrent.files
    } else {
      resolvedFiles = nil
    }
    return await HardlinkDetector.inspectTorrent(
      torrent,
      files: resolvedFiles,
      profile: selectedProfile
    )
  }

  func inspectHardlinks(
    for torrents: [Torrent],
    filesByTorrentID: [TorrentID: [TorrentFile]] = [:]
  ) async -> BatchHardlinkInspectionSummary {
    var mergedFiles = filesByTorrentID
    if let cachedID = selectedTorrentFilesID,
      !selectedTorrentFiles.isEmpty,
      let selected = torrentsByID[cachedID], selected.files.isEmpty,
      selected.stableIdentityKey == selectedTorrentFilesIdentityKey,
      mergedFiles[cachedID] == nil
    {
      mergedFiles[cachedID] = selectedTorrentFiles
    }
    return await HardlinkDetector.inspectBatch(
      torrents: torrents,
      filesByTorrentID: mergedFiles,
      profile: selectedProfile
    )
  }

  func openLocalFileWithDefaultApp(_ fileURL: URL) async {
    if case .failure(let error) = await localFileOpener.openWithDefaultApp(fileURL) {
      showNotice(error.localizedDescription, style: .error)
    }
  }

  func openLocalFileInIINA(_ fileURL: URL) async {
    if case .failure(let error) = await localFileOpener.openInIINA(fileURL) {
      showNotice(error.localizedDescription, style: .error)
    }
  }

  func revealLocalURLInFinder(_ url: URL) async {
    if case .failure(let error) = await localFileOpener.revealInFinder(url) {
      showNotice(error.localizedDescription, style: .warning)
    }
  }

  func openTorrentRootWithDefaultApp(_ url: URL) async {
    let path = url.path
    let probe = await Task.detached(priority: .userInitiated) { () -> (exists: Bool, isDir: Bool) in
      var isDir: ObjCBool = false
      let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
      return (exists, isDir.boolValue)
    }.value

    guard probe.exists else {
      let message =
        LocalFileOpenError.fileNotFound(url.lastPathComponent).errorDescription
        ?? L10n.string(
          "Local path is not accessible. Check that the folder or remote mount is available."
        )
      showNotice(message, style: .warning)
      return
    }
    if probe.isDir {
      await revealLocalURLInFinder(url)
    } else {
      await openLocalFileWithDefaultApp(url)
    }
  }

  func revealTorrentInFinder(_ torrent: Torrent) async {
    guard let location = resolveTorrentRootLocation(for: torrent) else {
      showNotice(
        L10n.string(
          "Local path is not accessible. Check that the folder or remote mount is available."
        ),
        style: .warning
      )
      return
    }

    let targetPath = location.targetURL?.path
    let basePath = location.baseDirectory.path
    let resolvedTarget: URL? = await Task.detached(priority: .userInitiated) {
      if let targetPath, FileManager.default.fileExists(atPath: targetPath) {
        return URL(fileURLWithPath: targetPath)
      }
      if FileManager.default.fileExists(atPath: basePath) {
        return URL(fileURLWithPath: basePath)
      }
      return nil
    }.value

    if let resolvedTarget {
      await revealLocalURLInFinder(resolvedTarget)
      return
    }

    showNotice(
      L10n.string(
        "Local path is not accessible. Check that the folder or remote mount is available."
      ),
      style: .warning
    )
  }

  // MARK: - Notices

  func showNotice(_ message: String, style: ActionNotice.Style) {
    let redactedMessage = SensitiveTextRedactor.redactSensitiveText(message)
    noticeDismissTask?.cancel()
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if reduceMotion {
      actionNotice = ActionNotice(message: redactedMessage, style: style)
    } else {
      withAnimation(.easeOut(duration: 0.2)) {
        actionNotice = ActionNotice(message: redactedMessage, style: style)
      }
    }
    noticeDismissTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      guard !Task.isCancelled, let self else { return }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        self.actionNotice = nil
      } else {
        withAnimation(.easeIn(duration: 0.2)) {
          self.actionNotice = nil
        }
      }
    }
  }

  // MARK: - Persistence & Lifecycle Helpers

  private static func loadProfiles(
    from userDefaults: UserDefaults,
    credentialStore: any CredentialStoring
  ) -> ProfileLoadResult {
    PurePTStore(userDefaults: userDefaults, credentialStore: credentialStore)
      .loadProfilesWithCredentials()
  }

  private func syncCredentialStore(
    for profile: ServerProfile,
    clearStoredPasswordIfEmpty: Bool
  ) -> CredentialSaveStatus {
    if profile.password.isEmpty
      && failedCredentialLoadIDs.contains(profile.id)
      && !clearStoredPasswordIfEmpty
      && !pendingCredentialSaveIDs.contains(profile.id)
    {
      return .skippedUnchangedDueToLoadFailure
    }
    do {
      try credentialStore.savePassword(profile.password, for: profile.id)
      pendingCredentialMigrationIDs.remove(profile.id)
      pendingCredentialSaveIDs.remove(profile.id)
      failedCredentialLoadIDs.remove(profile.id)
      return .saved
    } catch {
      pendingCredentialSaveIDs.insert(profile.id)
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to save RPC credential to Keychain: \(errorDesc, privacy: .public)"
      )
      showNotice(
        L10n.format("Could not save RPC password to Keychain: %@", errorDesc),
        style: .error
      )
      return .failed(errorDesc)
    }
  }

  private func deleteCredentialFromStore(for profileID: UUID) {
    pendingCredentialMigrationIDs.remove(profileID)
    pendingCredentialSaveIDs.remove(profileID)
    failedCredentialLoadIDs.remove(profileID)
    do {
      try credentialStore.deletePassword(for: profileID)
    } catch {
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to delete RPC credential from Keychain: \(errorDesc, privacy: .public)"
      )
    }
  }

  private func retryPendingCredentialSavesInternal() {
    guard !pendingCredentialSaveIDs.isEmpty else { return }
    for profile in profiles where pendingCredentialSaveIDs.contains(profile.id) {
      do {
        try credentialStore.savePassword(profile.password, for: profile.id)
        pendingCredentialSaveIDs.remove(profile.id)
        pendingCredentialMigrationIDs.remove(profile.id)
        failedCredentialLoadIDs.remove(profile.id)
      } catch {
        let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        Self.logger.debug(
          "Retry saving RPC credential to Keychain failed: \(errorDesc, privacy: .public)"
        )
      }
    }
  }

  private func persistProfiles() {
    if !suppressPendingCredentialRetryInPersist && !pendingCredentialSaveIDs.isEmpty {
      retryPendingCredentialSavesInternal()
    }

    if !pendingCredentialMigrationIDs.isEmpty {
      for profile in profiles where pendingCredentialMigrationIDs.contains(profile.id) {
        guard !profile.password.isEmpty else {
          pendingCredentialMigrationIDs.remove(profile.id)
          continue
        }
        if (try? credentialStore.savePassword(profile.password, for: profile.id)) != nil {
          pendingCredentialMigrationIDs.remove(profile.id)
        }
      }
    }

    do {
      try profileStore.saveProfiles(profiles, pendingMigrationIDs: pendingCredentialMigrationIDs)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to save server profiles: \(errorDesc, privacy: .public)")
      showNotice(
        L10n.format("Could not save server profiles: %@", errorDesc),
        style: .error
      )
      return
    }

    if backgroundAutomationEnabled {
      PurePTAppShortcuts.updateAppShortcutParameters()
    }
  }

  private static func loadHitAndRunPolicy(from userDefaults: UserDefaults) -> HitAndRunPolicy {
    PurePTStore(userDefaults: userDefaults).loadHitAndRunPolicy()
  }

  private func persistHitAndRunPolicy() {
    do {
      try profileStore.saveHitAndRunPolicy(hitAndRunPolicy)
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to save Hit & Run policy: \(errorDesc, privacy: .public)")
      showNotice(
        L10n.format("Could not save Hit & Run policy: %@", errorDesc),
        style: .error
      )
    }
  }

  private static func loadReclaimCriteria(from userDefaults: UserDefaults) -> ReclaimCriteria {
    guard let data = userDefaults.data(forKey: Keys.reclaimCriteria),
      let decoded = try? JSONDecoder().decode(ReclaimCriteria.self, from: data)
    else {
      return ReclaimCriteria()
    }
    return decoded
  }

  private func persistReclaimCriteria() {
    if let data = try? JSONEncoder().encode(reclaimCriteria) {
      userDefaults.set(data, forKey: Keys.reclaimCriteria)
    }
  }

  private static func loadWatchFolderSettings(
    from userDefaults: UserDefaults
  ) -> WatchFolderSettings {
    guard let data = userDefaults.data(forKey: Keys.watchFolderSettings),
      let decoded = try? JSONDecoder().decode(WatchFolderSettings.self, from: data)
    else {
      return WatchFolderSettings()
    }
    return decoded
  }

  private func persistWatchFolderSettings() {
    if let data = try? JSONEncoder().encode(watchFolderSettings) {
      userDefaults.set(data, forKey: Keys.watchFolderSettings)
    }
  }

  private static func loadNotificationSettings(
    from userDefaults: UserDefaults
  ) -> NotificationSettings {
    guard let data = userDefaults.data(forKey: Keys.notificationSettings),
      let decoded = try? JSONDecoder().decode(NotificationSettings.self, from: data)
    else {
      return NotificationSettings()
    }
    return decoded
  }

  var dockTilePresentation: DockTilePresentation {
    DockTilePresentation.build(
      mode: dockBadgeMode,
      isConnected: connectionState.isConnected,
      torrents: torrents,
      totalDownloadSpeed: totalDownloadSpeed
    )
  }

  func syncDockTile() {
    dockTileUpdater.apply(dockTilePresentation)
  }

  func resetDockTile() {
    dockTileUpdater.reset()
  }

  private func persistNotificationSettings() {
    if let data = try? JSONEncoder().encode(notificationSettings) {
      userDefaults.set(data, forKey: Keys.notificationSettings)
    }
  }

  private static func loadPushNotificationSettings(
    from userDefaults: UserDefaults
  ) -> PushNotificationSettings {
    guard let data = userDefaults.data(forKey: Keys.pushNotificationSettings),
      let decoded = try? JSONDecoder().decode(PushNotificationSettings.self, from: data)
    else {
      return PushNotificationSettings()
    }
    return decoded
  }

  private static func loadTrackerQuotaAlertPolicy(
    from userDefaults: UserDefaults
  ) -> TrackerQuotaAlertPolicy {
    guard let data = userDefaults.data(forKey: Keys.trackerQuotaAlertPolicy),
      let decoded = try? JSONDecoder().decode(TrackerQuotaAlertPolicy.self, from: data)
    else {
      return TrackerQuotaAlertPolicy()
    }
    return decoded
  }

  private func persistPushNotificationSettings() {
    if let data = try? JSONEncoder().encode(pushNotificationSettings) {
      userDefaults.set(data, forKey: Keys.pushNotificationSettings)
    }
  }

  private func persistTrackerQuotaAlertPolicy() {
    if let data = try? JSONEncoder().encode(trackerQuotaAlertPolicy) {
      userDefaults.set(data, forKey: Keys.trackerQuotaAlertPolicy)
    }
  }

  private static let logger = Logger(subsystem: "com.purept.app", category: "AppState")

  private static func loadTableColumnCustomization(
    from userDefaults: UserDefaults
  ) -> TableColumnCustomization<Torrent> {
    guard let data = userDefaults.data(forKey: Keys.tableColumnCustomization) else {
      return TableColumnCustomization<Torrent>()
    }
    do {
      return try JSONDecoder().decode(TableColumnCustomization<Torrent>.self, from: data)
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      logger.error("Failed to decode table column customization: \(detail, privacy: .public)")
      return TableColumnCustomization<Torrent>()
    }
  }

  private func persistTableColumnCustomization() {
    do {
      let data = try JSONEncoder().encode(tableColumnCustomization)
      userDefaults.set(data, forKey: Keys.tableColumnCustomization)
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error("Failed to encode table column customization: \(detail, privacy: .public)")
    }
  }

  private struct DerivedTorrentSummary {
    let activeCount: Int
    let downloadingCount: Int
    let seedingCount: Int
    let pausedCount: Int
    let errorCount: Int
    let trackerGroups: [TrackerGroup]
    let labelGroups: [LabelGroup]
    let knownLabels: [String]
    let discoveredDownloadDirs: [DiscoveredDownloadDirectory]
  }

  private enum InFlightActionKey: Hashable {
    case startStop(TorrentID)
    case startStopAll
    case bandwidth(TorrentID)
    case queue(TorrentID)
    case queueAll
    case fileWanted(torrentID: TorrentID, fileIndex: Int)
    case filePriority(torrentID: TorrentID, fileIndex: Int)

    var torrentID: TorrentID? {
      switch self {
      case .startStop(let id), .bandwidth(let id), .queue(let id):
        return id
      case .fileWanted(let torrentID, _), .filePriority(let torrentID, _):
        return torrentID
      case .startStopAll, .queueAll:
        return nil
      }
    }
  }

  private var hasActiveStartStopAction: Bool {
    inFlightActionKeys.contains { key in
      switch key {
      case .startStop, .startStopAll:
        return true
      case .bandwidth, .queue, .queueAll, .fileWanted, .filePriority:
        return false
      }
    }
  }

  private struct OptimisticTorrentOverlay {
    var status: TorrentStatus?
    var rateDownload: Int64?
    var rateUpload: Int64?
    var eta: Int64?
    var bandwidthUpdate: TorrentBandwidthUpdate?
    var queuePosition: Int?

    var isEmpty: Bool {
      status == nil
        && rateDownload == nil
        && rateUpload == nil
        && eta == nil
        && bandwidthUpdate == nil
        && queuePosition == nil
    }

    func applying(to torrent: Torrent) -> Torrent {
      torrent.updatingOptimisticFields(
        status: status,
        rateDownload: rateDownload,
        rateUpload: rateUpload,
        eta: eta,
        downloadLimited: bandwidthUpdate?.downloadLimited,
        downloadLimit: bandwidthUpdate?.downloadLimit,
        uploadLimited: bandwidthUpdate?.uploadLimited,
        uploadLimit: bandwidthUpdate?.uploadLimit,
        honorsSessionLimits: bandwidthUpdate?.honorsSessionLimits,
        bandwidthPriority: bandwidthUpdate?.bandwidthPriority,
        queuePosition: queuePosition
      )
    }
  }

  private func invalidateFilteredTorrentsCache() {
    cachedFilteredTorrents = nil
    cachedFilteredTorrentIDSet = nil
    cachedSelectedTorrents = nil
    invalidateSelectedLabelsCache()
  }

  private struct ReclaimChange: Equatable {
    static let none = ReclaimChange()
    static let payload = ReclaimChange(
      invalidatesReport: true,
      invalidatesPayload: true,
      invalidatesRemovalSafety: true
    )

    var invalidatesReport: Bool = false
    var invalidatesPayload: Bool = false
    var invalidatesRemovalSafety: Bool = false

    mutating func include(_ torrent: Torrent, previous: Torrent?) {
      if invalidatesPayload && invalidatesReport && invalidatesRemovalSafety { return }
      guard let previous, SeedingReclaimer.payloadGroupingFieldsMatch(previous, torrent) else {
        self = .payload
        return
      }
      if !invalidatesRemovalSafety
        && !AppState.removalSafetyMetadataMatches(previous, torrent)
      {
        invalidatesRemovalSafety = true
      }
      if !invalidatesReport && !SeedingReclaimer.reclaimRelevantFieldsMatch(previous, torrent) {
        invalidatesReport = true
      }
    }
  }

  nonisolated private static func removalSafetyMetadataMatches(
    _ lhs: Torrent,
    _ rhs: Torrent
  ) -> Bool {
    lhs.transmissionID == rhs.transmissionID
      && lhs.addedDate.bitPattern == rhs.addedDate.bitPattern
      && lhs.totalSize == rhs.totalSize
  }

  private func invalidateReclaimCaches(for change: ReclaimChange) {
    guard change != .none else { return }
    if change.invalidatesRemovalSafety {
      removalSafetyRevision &+= 1
      if pendingRemoval != nil || isDiskReclaimerPresented {
        removalSafetyFingerprintRecomputeCountForTesting += 1
        cachedRemovalSafetyFingerprint = (
          removalSafetyRevision,
          RemovalSafetyKey.PayloadFingerprint(torrents: untrackedTorrents)
        )
      } else {
        cachedRemovalSafetyFingerprint = nil
      }
    }
    if change.invalidatesPayload {
      activePayloadGrouping?.cancel()
      activePayloadGrouping = nil
      cachedPayloadGroups = nil
      payloadGroupingRevision &+= 1
    }
    if change.invalidatesReport {
      cachedReclaimReport = nil
      cancelActiveReclaimReportBuild()
      reclaimInputsRevision &+= 1
    }
  }

  private static func directoryInputsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.downloadDir == rhs.downloadDir && lhs.addedDate == rhs.addedDate
  }

  private func rebuildTorrentIndexesAndDerivedCaches(previous: [Torrent]) {
    var change: ReclaimChange =
      previous.count == torrents.count && torrentsByID.count == previous.count ? .none : .payload
    var index: [TorrentID: Torrent] = [:]
    index.reserveCapacity(torrents.count)
    // Compare rows during indexing. A hash alone may identify multiple Transmission rows.
    var reuseDirectories = previous.count == torrents.count
    for (offset, torrent) in torrents.enumerated() {
      index[torrent.id] = torrent
      if change != .payload {
        change.include(torrent, previous: torrentsByID[torrent.id])
        if !change.invalidatesRemovalSafety && previous[offset].id != torrent.id {
          change.invalidatesRemovalSafety = true
        }
      }
      if reuseDirectories && !Self.directoryInputsMatch(previous[offset], torrent) {
        reuseDirectories = false
      }
    }
    untrackedTorrents = torrents
    invalidateReclaimCaches(for: index.count == torrents.count ? change : .payload)
    torrentsByID = index
    torrentDeltaIdentityIndex = TorrentDeltaIdentityIndex(torrents: torrents)
    torrentSearchIndex.invalidate()
    cachedDerivedSummary = nil
    cachedSeedingAnalytics = nil
    invalidateActiveFleetSummaries()
    invalidateFilteredTorrentsCache()
    rebuildHitAndRunEvaluations()
    selectionObservationStore.prune(retaining: { torrentsByID[$0] != nil })
    syncStructuralSummaryCaches(reuseDirectories: reuseDirectories)
    syncFleetTelemetryCaches()
    fleetSearchRevision &+= 1
  }

  private static func derivedSummaryContributionMatches(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.isActive == rhs.isActive
      && lhs.status.isDownloadingGroup == rhs.status.isDownloadingGroup
      && lhs.status.isSeedingGroup == rhs.status.isSeedingGroup
      && lhs.status.isPaused == rhs.status.isPaused
      && lhs.hasError == rhs.hasError
      && lhs.hasTrackerAnnounceError == rhs.hasTrackerAnnounceError
      && lhs.primaryTrackerHost == rhs.primaryTrackerHost
      && lhs.labels == rhs.labels
  }

  private static func fleetSearchRelevantFieldsMatch(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    TorrentSearchIndex.searchableFieldsMatch(lhs, rhs)
      && lhs.status == rhs.status
      && lhs.hasError == rhs.hasError
      && lhs.error == rhs.error
      && lhs.errorString == rhs.errorString
  }

  private func matchesSidebarFilterKey(_ previous: Torrent, _ next: Torrent) -> Bool {
    switch sidebarFilter {
    case .status(.all):
      return true
    case .status(.hitAndRun):
      // Checked via applyIncrementalHitAndRunUpdate to avoid duplicate policy evaluation.
      return true
    case .status(let filter):
      return filter.matches(previous, policy: hitAndRunPolicy)
        == filter.matches(next, policy: hitAndRunPolicy)
    case .tracker(let host):
      let prevMatches = previous.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
      let nextMatches = next.primaryTrackerHost?.caseInsensitiveCompare(host) == .orderedSame
      return prevMatches == nextMatches
    case .label(let label):
      return previous.hasLabel(label) == next.hasLabel(label)
    }
  }

  private func refreshCachedFilteredTorrentsValues(changedTorrents: [Torrent]) {
    cachedSelectedTorrents = nil
    guard !changedTorrents.isEmpty else { return }
    guard var refreshed = cachedFilteredTorrents else {
      if !selectedTorrentIDs.isEmpty {
        invalidateSelectedLabelsCache()
      }
      return
    }
    cachedFilteredTorrents = nil
    let checkSelectedLabels = !selectedTorrentIDs.isEmpty
    var selectedLabelsDidChange = false
    if changedTorrents.count == 1, let single = changedTorrents.first {
      if let index = refreshed.firstIndex(where: { $0.id == single.id }) {
        if checkSelectedLabels && selectedTorrentIDs.contains(single.id)
          && refreshed[index].labels != single.labels
        {
          selectedLabelsDidChange = true
        }
        refreshed[index] = single
      }
    } else if changedTorrents.count >= refreshed.count / 2 {
      for index in refreshed.indices {
        if let updated = torrentsByID[refreshed[index].id] {
          if checkSelectedLabels && !selectedLabelsDidChange
            && selectedTorrentIDs.contains(updated.id)
            && refreshed[index].labels != updated.labels
          {
            selectedLabelsDidChange = true
          }
          refreshed[index] = updated
        }
      }
    } else {
      var changedByID: [TorrentID: Torrent] = [:]
      changedByID.reserveCapacity(changedTorrents.count)
      for torrent in changedTorrents {
        changedByID[torrent.id] = torrent
      }
      for index in refreshed.indices {
        if let updated = changedByID[refreshed[index].id] {
          if checkSelectedLabels && !selectedLabelsDidChange
            && selectedTorrentIDs.contains(updated.id)
            && refreshed[index].labels != updated.labels
          {
            selectedLabelsDidChange = true
          }
          refreshed[index] = updated
        }
      }
    }
    cachedFilteredTorrents = refreshed
    if selectedLabelsDidChange {
      invalidateSelectedLabelsCache()
    }
  }

  private func applyDeltaTorrents(
    _ merged: [Torrent],
    changedTorrents: [Torrent],
    removedIDs: [TorrentID],
    reboundIdentityIndex: TorrentDeltaIdentityIndex? = nil
  ) {
    let previousTorrents = torrents
    let hadDuplicateTorrentIDs = torrentsByID.count != previousTorrents.count
    let reboundIndex: TorrentDeltaIdentityIndex?
    if let reboundIdentityIndex, reboundIdentityIndex.matches(merged) {
      reboundIndex = reboundIdentityIndex
    } else {
      reboundIndex = torrentDeltaIdentityIndex?.rebindingAfterInPlaceUpdates(
        from: previousTorrents,
        to: merged,
        changedTorrents: changedTorrents,
        removedIDs: removedIDs
      )
    }
    suppressTorrentsDidSetRebuild = true
    torrents = merged
    suppressTorrentsDidSetRebuild = false
    // An equal full sync skips didSet, so restore the fast path on the structural tick.
    torrentDeltaIdentityIndex = reboundIndex ?? TorrentDeltaIdentityIndex(torrents: merged)

    let currentLocaleID = L10n.currentLocale
    let hasSearchQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let shouldUpdateSearchIndex = torrentSearchIndex.isBuilt
    // Distinct Transmission rows can share a hash, so ID-based refresh needs a unique index.
    let hasUniqueIndexAndStableCount =
      removedIDs.isEmpty
      && torrentsByID.count == previousTorrents.count
      && previousTorrents.count == merged.count
    var canPreserveFilteredCache =
      cachedFilteredTorrents != nil
      && cachedFilteredTorrentIDSet != nil
      && hasUniqueIndexAndStableCount
      && (!hasSearchQuery
        || (shouldUpdateSearchIndex && torrentSearchIndex.localeIdentifier == currentLocaleID))
    var canPreserveDerivedSummary = cachedDerivedSummary != nil && hasUniqueIndexAndStableCount
    let activeComparator = TorrentSortComparator(
      column: sortOption,
      order: sortAscending ? .forward : .reverse
    )

    var fleetSearchRelevantChanged = !removedIDs.isEmpty
    var reclaimChange: ReclaimChange =
      removedIDs.isEmpty && !hadDuplicateTorrentIDs ? .none : .payload
    var activityChanged = false
    var reuseDirectories = hasUniqueIndexAndStableCount
    var searchableUpdated: [Torrent] = []
    if shouldUpdateSearchIndex {
      searchableUpdated.reserveCapacity(changedTorrents.count)
    }

    for torrent in changedTorrents {
      guard let previous = torrentsByID[torrent.id] else {
        reuseDirectories = false
        fleetSearchRelevantChanged = true
        reclaimChange = .payload
        canPreserveFilteredCache = false
        canPreserveDerivedSummary = false
        if shouldUpdateSearchIndex {
          searchableUpdated.append(torrent)
        }
        continue
      }
      reclaimChange.include(torrent, previous: previous)
      if reuseDirectories && !Self.directoryInputsMatch(previous, torrent) {
        reuseDirectories = false
        // The derived summary also contains the discovered download directories.
        canPreserveDerivedSummary = false
      }
      if !fleetSearchRelevantChanged && !Self.fleetSearchRelevantFieldsMatch(previous, torrent) {
        fleetSearchRelevantChanged = true
      }
      if canPreserveDerivedSummary && !Self.derivedSummaryContributionMatches(previous, torrent) {
        canPreserveDerivedSummary = false
      }
      if previous.isActive != torrent.isActive {
        activityChanged = true
      }
      let searchableMatch =
        (shouldUpdateSearchIndex || (canPreserveFilteredCache && hasSearchQuery))
        ? TorrentSearchIndex.searchableFieldsMatch(previous, torrent)
        : true
      if shouldUpdateSearchIndex && !searchableMatch {
        searchableUpdated.append(torrent)
      }
      if canPreserveFilteredCache {
        let filterUnchanged: Bool
        if case .status(.hitAndRun) = sidebarFilter {
          if let previousEval = hitAndRunEvaluationsByID[torrent.id],
            previousEval.secondsSeeding == max(0, previous.secondsSeeding),
            previousEval.currentRatio.bitPattern == previous.uploadRatio.bitPattern
          {
            filterUnchanged = true
          } else {
            filterUnchanged = false
          }
        } else {
          filterUnchanged = matchesSidebarFilterKey(previous, torrent)
        }
        if !filterUnchanged
          || !activeComparator.sortKeyMatches(previous, torrent)
          || (hasSearchQuery && !searchableMatch)
        {
          canPreserveFilteredCache = false
        }
      }
    }

    for id in removedIDs {
      torrentsByID.removeValue(forKey: id)
    }
    if shouldUpdateSearchIndex {
      torrentSearchIndex.applyDelta(
        allTorrents: merged,
        updated: searchableUpdated,
        removedIDs: removedIDs,
        localeIdentifier: currentLocaleID
      )
    }
    for torrent in changedTorrents {
      torrentsByID[torrent.id] = torrent
    }
    let hrProtectedChanged = applyIncrementalHitAndRunUpdate(
      updated: changedTorrents,
      removedIDs: removedIDs
    )
    if case .status(.hitAndRun) = sidebarFilter, hrProtectedChanged {
      canPreserveFilteredCache = false
    }
    if !removedIDs.isEmpty {
      selectionObservationStore.prune(removedIDs: removedIDs)
    }
    if !canPreserveDerivedSummary {
      cachedDerivedSummary = nil
    }
    invalidateReclaimCaches(for: torrentsByID.count == merged.count ? reclaimChange : .payload)
    cachedSeedingAnalytics = nil
    invalidateActiveFleetSummaries()
    if canPreserveFilteredCache {
      refreshCachedFilteredTorrentsValues(changedTorrents: changedTorrents)
    } else {
      invalidateFilteredTorrentsCache()
    }
    syncStructuralSummaryCaches(reuseDirectories: reuseDirectories)
    syncFleetTelemetryCaches()
    if fleetSearchRelevantChanged {
      fleetSearchRevision &+= 1
    } else if activityChanged {
      fleetActivityRevision &+= 1
    }
  }

  internal func applyDeltaTorrentsForTesting(
    _ merged: [Torrent],
    changedTorrents: [Torrent],
    removedIDs: [TorrentID] = []
  ) {
    applyDeltaTorrents(merged, changedTorrents: changedTorrents, removedIDs: removedIDs)
  }

  private func syncStructuralSummaryCaches(reuseDirectories: Bool = false) {
    let summary = resolvedDerivedSummary(reuseDirectories: reuseDirectories)
    let nextFilterCounts = SidebarFilterCounts(
      all: torrents.count,
      active: summary.activeCount,
      downloading: summary.downloadingCount,
      seeding: summary.seedingCount,
      hitAndRun: cachedProtectedTorrentCount,
      paused: summary.pausedCount,
      errors: summary.errorCount
    )
    if nextFilterCounts != filterCounts {
      filterCounts = nextFilterCounts
    }
    if summary.trackerGroups != trackerGroups {
      trackerGroups = summary.trackerGroups
    }
    if summary.labelGroups != labelGroups {
      labelGroups = summary.labelGroups
    }
    if summary.knownLabels != knownLabels {
      knownLabels = summary.knownLabels
    }
    if summary.discoveredDownloadDirs != discoveredDownloadDirs {
      discoveredDownloadDirs = summary.discoveredDownloadDirs
    }
    let nextHasAny = !torrents.isEmpty
    if nextHasAny != hasAnyTorrents {
      hasAnyTorrents = nextHasAny
    }
    syncSelectionAndFilterSummaryCaches()
  }

  private func syncSelectionAndFilterSummaryCaches() {
    let currentLocaleID = L10n.currentLocale
    if torrentSearchIndex.isBuilt && torrentSearchIndex.localeIdentifier != currentLocaleID {
      torrentSearchIndex.invalidate()
    }
    let locale = Locale(identifier: currentLocaleID)
    let preparedQuery = TorrentSearchIndex.prepareQuery(searchQuery, locale: locale)

    let needsVisibilityScanForFiltered = cachedFilteredTorrents == nil && !preparedQuery.isEmpty
    let needsVisibilityScanForSelection =
      !selectedTorrentIDs.isEmpty
      && cachedFilteredTorrentIDSet == nil
      && !preparedQuery.isEmpty
    if needsVisibilityScanForFiltered || needsVisibilityScanForSelection {
      torrentSearchIndex.ensureBuilt(
        torrents: torrents,
        localeIdentifier: currentLocaleID
      )
    }

    func isVisible(_ torrent: Torrent) -> Bool {
      guard matchesSidebarFilter(torrent) else { return false }
      guard !preparedQuery.isEmpty else { return true }
      return torrentSearchIndex.matches(torrent: torrent, preparedQuery: preparedQuery)
    }

    let nextHasFiltered: Bool
    if let cached = cachedFilteredTorrents {
      nextHasFiltered = !cached.isEmpty
    } else if preparedQuery.isEmpty {
      switch sidebarFilter {
      case .status(let filter):
        nextHasFiltered = filterCounts.count(for: filter) > 0
      case .tracker, .label:
        nextHasFiltered = torrents.contains { matchesSidebarFilter($0) }
      }
    } else {
      nextHasFiltered = torrents.contains(where: isVisible)
    }
    if nextHasFiltered != hasFilteredTorrents {
      hasFilteredTorrents = nextHasFiltered
    }

    var visibleSelectedCount = 0
    var allPaused = true
    if !selectedTorrentIDs.isEmpty {
      let cachedIDSet = cachedFilteredTorrentIDSet
      for id in selectedTorrentIDs {
        guard let torrent = torrentsByID[id] else { continue }
        let visible = cachedIDSet?.contains(id) ?? isVisible(torrent)
        guard visible else { continue }
        visibleSelectedCount += 1
        if !torrent.status.isPaused {
          allPaused = false
        }
      }
    }
    let nextHasSelected = visibleSelectedCount > 0
    let nextAllSelectedPaused = nextHasSelected && allPaused
    if nextHasSelected != hasSelectedTorrents {
      hasSelectedTorrents = nextHasSelected
    }
    if nextAllSelectedPaused != allSelectedTorrentsPaused {
      allSelectedTorrentsPaused = nextAllSelectedPaused
    }
  }

  private func applyOptimisticTorrentUpdates(_ updatedByID: [TorrentID: Torrent]) {
    guard !updatedByID.isEmpty else { return }
    var nextTorrents: [Torrent] = []
    nextTorrents.reserveCapacity(torrents.count)
    var changedTorrents: [Torrent] = []
    for existing in torrents {
      if let updated = updatedByID[existing.id], updated != existing {
        nextTorrents.append(updated)
        changedTorrents.append(updated)
      } else {
        nextTorrents.append(existing)
      }
    }
    guard !changedTorrents.isEmpty else { return }
    applyDeltaTorrents(
      nextTorrents,
      changedTorrents: changedTorrents,
      removedIDs: []
    )
    reconcileInspectedSelection()
  }

  private func resolvedDerivedSummary(reuseDirectories: Bool) -> DerivedTorrentSummary {
    _ = torrents
    if let cached = cachedDerivedSummary {
      return cached
    }

    var activeCount = 0
    var downloadingCount = 0
    var seedingCount = 0
    var pausedCount = 0
    var errorCount = 0
    var countsByHost: [String: (total: Int, errors: Int)] = [:]
    var countsByLabelKey: [String: (displayName: String, count: Int)] = [:]
    var directoryStats: [String: (count: Int, latestAddedDate: TimeInterval)] = [:]

    for torrent in torrents {
      if torrent.isActive { activeCount += 1 }
      if torrent.status.isDownloadingGroup { downloadingCount += 1 }
      if torrent.status.isSeedingGroup { seedingCount += 1 }
      if torrent.status.isPaused { pausedCount += 1 }
      if torrent.hasError { errorCount += 1 }

      if let host = torrent.primaryTrackerHost, !host.isEmpty {
        var entry = countsByHost[host] ?? (total: 0, errors: 0)
        entry.total += 1
        if torrent.hasTrackerAnnounceError {
          entry.errors += 1
        }
        countsByHost[host] = entry
      }

      var seenForTorrent = Set<String>()
      for label in torrent.labels {
        let key = label.lowercased()
        guard seenForTorrent.insert(key).inserted else { continue }
        if var existing = countsByLabelKey[key] {
          if label < existing.displayName {
            existing.displayName = label
          }
          existing.count += 1
          countsByLabelKey[key] = existing
        } else {
          countsByLabelKey[key] = (displayName: label, count: 1)
        }
      }

      if !reuseDirectories,
        let dirPath = DownloadDirectoryCatalog.normalizePath(torrent.downloadDir)
      {
        let addedDate = torrent.addedDate.isFinite ? torrent.addedDate : 0
        if var existing = directoryStats[dirPath] {
          existing.count += 1
          existing.latestAddedDate = max(existing.latestAddedDate, addedDate)
          directoryStats[dirPath] = existing
        } else {
          directoryStats[dirPath] = (count: 1, latestAddedDate: addedDate)
        }
      }
    }

    let trackerGroups = countsByHost.map { host, entry in
      TrackerGroup(host: host, torrentCount: entry.total, errorCount: entry.errors)
    }
    .sorted { $0.host.localizedCaseInsensitiveCompare($1.host) == .orderedAscending }

    let labelGroups = countsByLabelKey.values
      .map { LabelGroup(name: $0.displayName, torrentCount: $0.count) }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    let directories: [DiscoveredDownloadDirectory]
    if reuseDirectories {
      directories = discoveredDownloadDirs
    } else {
      directorySummaryRecomputeCountForTesting += 1
      directories = DownloadDirectoryCatalog.sortedDiscoveredDirectories(from: directoryStats)
    }

    let summary = DerivedTorrentSummary(
      activeCount: activeCount,
      downloadingCount: downloadingCount,
      seedingCount: seedingCount,
      pausedCount: pausedCount,
      errorCount: errorCount,
      trackerGroups: trackerGroups,
      labelGroups: labelGroups,
      knownLabels: labelGroups.map(\.name),
      discoveredDownloadDirs: directories
    )
    cachedDerivedSummary = summary
    derivedSummaryRecomputeCountForTesting += 1
    return summary
  }

  private func clearInFlightActionsAndOverlays() {
    inFlightActionKeys.removeAll()
    activeOptimisticTorrentOverlays.removeAll()
    activeOptimisticFileWanted.removeAll()
    activeOptimisticFilePriority.removeAll()
    if !pendingActionTorrentIDs.isEmpty {
      pendingActionTorrentIDs = []
    }
  }

  private func syncPendingActionTorrentIDs() {
    var nextIDs = Set<TorrentID>()
    for key in inFlightActionKeys {
      if let id = key.torrentID {
        nextIDs.insert(id)
      }
    }
    if pendingActionTorrentIDs != nextIDs {
      pendingActionTorrentIDs = nextIDs
    }
  }

  private func applyingOptimisticOverlays(to incoming: [Torrent]) -> [Torrent] {
    guard !activeOptimisticTorrentOverlays.isEmpty else { return incoming }
    return incoming.map { torrent in
      guard let overlay = activeOptimisticTorrentOverlays[torrent.id] else {
        return torrent
      }
      return overlay.applying(to: torrent)
    }
  }

  private func clearStartStopOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.status = nil
      overlay.rateDownload = nil
      overlay.rateUpload = nil
      overlay.eta = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  private func rollbackStatusFields(from snapshotsByID: [TorrentID: Torrent]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, snapshot) in snapshotsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(
        status: snapshot.status,
        rateDownload: snapshot.rateDownload,
        rateUpload: snapshot.rateUpload,
        eta: snapshot.eta
      )
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  private func clearBandwidthOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.bandwidthUpdate = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  private func rollbackBandwidthFields(from snapshotsByID: [TorrentID: Torrent]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, snapshot) in snapshotsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(
        downloadLimited: snapshot.downloadLimited,
        downloadLimit: snapshot.downloadLimit,
        uploadLimited: snapshot.uploadLimited,
        uploadLimit: snapshot.uploadLimit,
        honorsSessionLimits: snapshot.honorsSessionLimits,
        bandwidthPriority: snapshot.bandwidthPriority
      )
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  private func clearQueueOptimisticState(for ids: [TorrentID], keys: [InFlightActionKey]) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    for id in ids {
      guard var overlay = activeOptimisticTorrentOverlays[id] else { continue }
      overlay.queuePosition = nil
      if overlay.isEmpty {
        activeOptimisticTorrentOverlays.removeValue(forKey: id)
      } else {
        activeOptimisticTorrentOverlays[id] = overlay
      }
    }
    syncPendingActionTorrentIDs()
  }

  private func rollbackQueuePositions(_ oldPositionsByID: [TorrentID: Int]) {
    var reverted: [TorrentID: Torrent] = [:]
    for (id, oldPosition) in oldPositionsByID {
      guard let current = torrentsByID[id] else { continue }
      reverted[id] = current.updatingOptimisticFields(queuePosition: oldPosition)
    }
    applyOptimisticTorrentUpdates(reverted)
  }

  private func hasMatchingCachedFileStats(for torrentID: TorrentID) -> Bool {
    guard selectedTorrentFilesID == torrentID else { return false }
    if let liveTorrent = torrentsByID[torrentID] {
      return selectedTorrentFilesIdentityKey == liveTorrent.stableIdentityKey
    }
    return true
  }

  private func snapshotFileWanted(torrentID: TorrentID, indices: [Int]) -> [Int: Bool] {
    let sourceStats: [TorrentFileStat]
    if hasMatchingCachedFileStats(for: torrentID), !selectedTorrentFileStats.isEmpty {
      sourceStats = selectedTorrentFileStats
    } else {
      sourceStats = torrentsByID[torrentID]?.fileStats ?? []
    }
    var snapshot: [Int: Bool] = [:]
    for index in indices {
      snapshot[index] = index < sourceStats.count ? sourceStats[index].wanted : true
    }
    return snapshot
  }

  private func snapshotFilePriority(torrentID: TorrentID, indices: [Int]) -> [Int: Int] {
    let sourceStats: [TorrentFileStat]
    if hasMatchingCachedFileStats(for: torrentID), !selectedTorrentFileStats.isEmpty {
      sourceStats = selectedTorrentFileStats
    } else {
      sourceStats = torrentsByID[torrentID]?.fileStats ?? []
    }
    var snapshot: [Int: Int] = [:]
    for index in indices {
      snapshot[index] = index < sourceStats.count ? sourceStats[index].priority : 0
    }
    return snapshot
  }

  private func clearFileWantedOptimisticState(
    torrentID: TorrentID,
    indices: [Int],
    keys: [InFlightActionKey]
  ) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    if var map = activeOptimisticFileWanted[torrentID] {
      for index in indices {
        map.removeValue(forKey: index)
      }
      if map.isEmpty {
        activeOptimisticFileWanted.removeValue(forKey: torrentID)
      } else {
        activeOptimisticFileWanted[torrentID] = map
      }
    }
    syncPendingActionTorrentIDs()
  }

  private func clearFilePriorityOptimisticState(
    torrentID: TorrentID,
    indices: [Int],
    keys: [InFlightActionKey]
  ) {
    for key in keys {
      inFlightActionKeys.remove(key)
    }
    if var map = activeOptimisticFilePriority[torrentID] {
      for index in indices {
        map.removeValue(forKey: index)
      }
      if map.isEmpty {
        activeOptimisticFilePriority.removeValue(forKey: torrentID)
      } else {
        activeOptimisticFilePriority[torrentID] = map
      }
    }
    syncPendingActionTorrentIDs()
  }

  private func applyingOptimisticFileOverrides(
    to fileStats: [TorrentFileStat],
    torrentID: TorrentID
  ) -> [TorrentFileStat] {
    let wantedMap = activeOptimisticFileWanted[torrentID] ?? [:]
    let priorityMap = activeOptimisticFilePriority[torrentID] ?? [:]
    guard !wantedMap.isEmpty || !priorityMap.isEmpty else { return fileStats }
    return fileStats.enumerated().map { index, stat in
      let wanted = wantedMap[index]
      let priority = priorityMap[index]
      guard wanted != nil || priority != nil else { return stat }
      return stat.updating(wanted: wanted, priority: priority)
    }
  }

  private func applyOptimisticFileStats(
    torrentID: TorrentID,
    wantedUpdates: [Int: Bool],
    priorityUpdates: [Int: Int]
  ) {
    guard !wantedUpdates.isEmpty || !priorityUpdates.isEmpty else { return }
    let maxUpdatedIndex = max(
      wantedUpdates.keys.max() ?? -1,
      priorityUpdates.keys.max() ?? -1
    )

    if hasMatchingCachedFileStats(for: torrentID) {
      var stats = selectedTorrentFileStats
      let targetCount = max(stats.count, max(selectedTorrentFiles.count, maxUpdatedIndex + 1))
      while stats.count < targetCount {
        let index = stats.count
        let bytesCompleted =
          index < selectedTorrentFiles.count ? selectedTorrentFiles[index].bytesCompleted : 0
        stats.append(TorrentFileStat(bytesCompleted: bytesCompleted))
      }
      for index in 0..<stats.count {
        let wanted = wantedUpdates[index]
        let priority = priorityUpdates[index]
        if wanted != nil || priority != nil {
          stats[index] = stats[index].updating(wanted: wanted, priority: priority)
        }
      }
      if selectedTorrentFileStats != stats {
        selectedTorrentFileStats = stats
      }
    }

    if let currentTorrent = torrentsByID[torrentID], !currentTorrent.fileStats.isEmpty {
      var stats = currentTorrent.fileStats
      let targetCount = max(stats.count, maxUpdatedIndex + 1)
      while stats.count < targetCount {
        stats.append(TorrentFileStat())
      }
      for index in 0..<stats.count {
        let wanted = wantedUpdates[index]
        let priority = priorityUpdates[index]
        if wanted != nil || priority != nil {
          stats[index] = stats[index].updating(wanted: wanted, priority: priority)
        }
      }
      applyOptimisticTorrentUpdates([
        torrentID: currentTorrent.updatingOptimisticFields(fileStats: stats)
      ])
    }
  }

  private func rebuildHitAndRunEvaluations() {
    var evaluations: [TorrentID: HitAndRunEvaluation] = [:]
    evaluations.reserveCapacity(torrents.count)
    var protectedCount = 0
    var warningChanged = torrents.count != hitAndRunEvaluationsByID.count
    for torrent in torrents {
      let evaluation = hitAndRunPolicy.evaluate(for: torrent)
      if !warningChanged {
        let previous = hitAndRunEvaluationsByID[torrent.id]
        if previous == nil
          || previous?.isProtected != evaluation.isProtected
          || previous?.requiresRemovalWarning != evaluation.requiresRemovalWarning
        {
          warningChanged = true
        }
      }
      evaluations[torrent.id] = evaluation
      if evaluation.isProtected {
        protectedCount += 1
      }
    }
    hitAndRunEvaluationsByID = evaluations
    if cachedProtectedTorrentCount != protectedCount {
      cachedProtectedTorrentCount = protectedCount
    }
    if warningChanged {
      hitAndRunWarningRevision &+= 1
    }
  }

  @discardableResult
  private func applyIncrementalHitAndRunUpdate(
    updated: [Torrent],
    removedIDs: [TorrentID]
  ) -> Bool {
    untrackedTorrents = torrents
    guard !updated.isEmpty || !removedIDs.isEmpty else { return false }
    var protectedCount = cachedProtectedTorrentCount
    var protectedStatusChanged = !removedIDs.isEmpty
    var warningChanged = !removedIDs.isEmpty
    for id in removedIDs {
      if let removedEval = hitAndRunEvaluationsByID.removeValue(forKey: id),
        removedEval.isProtected
      {
        protectedCount -= 1
      }
    }
    for torrent in updated {
      let previousEval = hitAndRunEvaluationsByID[torrent.id]
      let oldWasProtected = previousEval?.isProtected ?? false
      let oldRequiredWarning = previousEval?.requiresRemovalWarning ?? false
      let newEval = hitAndRunPolicy.evaluate(for: torrent)
      hitAndRunEvaluationsByID[torrent.id] = newEval
      if previousEval == nil || oldWasProtected != newEval.isProtected {
        protectedStatusChanged = true
      }
      if previousEval == nil
        || oldWasProtected != newEval.isProtected
        || oldRequiredWarning != newEval.requiresRemovalWarning
      {
        warningChanged = true
      }
      if oldWasProtected != newEval.isProtected {
        protectedCount += newEval.isProtected ? 1 : -1
      }
    }
    let clampedCount = max(0, protectedCount)
    if cachedProtectedTorrentCount != clampedCount {
      cachedProtectedTorrentCount = clampedCount
    }
    if warningChanged {
      hitAndRunWarningRevision &+= 1
    }
    return protectedStatusChanged
  }

  func handleApplicationDidBecomeActive() async {
    let wasInactive = !isAppActive
    let wasOccluded = isUIOccluded
    isAppActive = true
    enqueueFleetControl { monitor in
      await monitor.setPausedInBackground(false)
    }
    guard wasInactive else { return }
    clearExpiredRemindLaterIfNeeded()
    if pausePollingInBackground {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    } else if wasOccluded && !isUIOccluded && (isPollingDesired || pollingTask != nil) {
      refreshNow()
    } else if isDeltaSyncAgeExceeded(at: nowProvider()) {
      if isPollingDesired || pollingTask != nil {
        refreshNow()
      } else if connectionState.isConnected {
        await refresh(forceSessionFetch: true, forceFullSync: true)
      }
    }
    if hasAttemptedLaunchUpdateCheck {
      await performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
    }
  }

  func handleSystemDidWake() async {
    hasCompletedFullTorrentSync = false
    deltaTicksSinceFullSync = 0
    pendingForceFullSync = true
    pendingForceSessionFetch = true
    if isPollingDesired || pollingTask != nil {
      refreshNow()
    } else if !pausePollingInBackground || isAppActive {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    }
  }

  private func installApplicationLifecycleObservers() {
    let center = NotificationCenter.default
    let becomeActive = center.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.handleApplicationDidBecomeActive()
      }
    }
    let resignActive = center.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.isAppActive = false
        if self.pausePollingInBackground {
          self.enqueueFleetControl { monitor in
            await monitor.setPausedInBackground(true)
          }
        }
      }
    }
    let didHide = center.addObserver(
      forName: NSApplication.didHideNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.isWindowOccluded = true
      }
    }
    let didUnhide = center.addObserver(
      forName: NSApplication.didUnhideNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: true)
      }
    }
    let occlusionChanged = center.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: true)
      }
    }
    let windowClosed = center.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.updateWindowOcclusionState(triggerRefreshIfVisible: false)
      }
    }
    lifecycleObserverBag.replace(with: [
      becomeActive, resignActive, didHide, didUnhide, occlusionChanged, windowClosed,
    ])
    let didWake = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.handleSystemDidWake()
      }
    }
    workspaceObserverBag.replace(with: [didWake])
  }

  private func updateWindowOcclusionState(triggerRefreshIfVisible: Bool) {
    guard let app = NSApp else { return }
    let wasOccluded = isUIOccluded
    let userWindows = app.windows.filter { $0.level == .normal && $0.canBecomeMain }
    let allOccluded = userWindows.allSatisfy { window in
      !window.isVisible || !window.occlusionState.contains(.visible)
    }
    isWindowOccluded = allOccluded
    if triggerRefreshIfVisible && wasOccluded && !isUIOccluded
      && (isPollingDesired || pollingTask != nil)
    {
      refreshNow()
    }
  }

  private func recordThroughputSample(at timestamp: Date) {
    let minSampleInterval = 0.5 * max(0.5, pollingInterval)
    globalThroughputHistory.record(
      at: timestamp,
      uploadSpeed: totalUploadSpeed,
      downloadSpeed: totalDownloadSpeed,
      minInterval: minSampleInterval
    )

    if let inspectedID = inspectedTorrentHistoryID,
      let inspectedTorrent = torrentsByID[inspectedID],
      inspectedTorrentHistoryIdentityKey == inspectedTorrent.stableIdentityKey
    {
      inspectedTorrentThroughputHistory.record(
        at: timestamp,
        uploadSpeed: inspectedTorrent.rateUpload,
        downloadSpeed: inspectedTorrent.rateDownload,
        minInterval: minSampleInterval
      )
    }
  }

  private func syncInspectedTorrentHistorySelection() {
    let singleID = selectedTorrentID
    let singleIdentityKey = singleID.flatMap { torrentsByID[$0]?.stableIdentityKey }
    guard
      singleID != inspectedTorrentHistoryID
        || singleIdentityKey != inspectedTorrentHistoryIdentityKey
    else {
      return
    }

    inspectedTorrentHistoryID = singleID
    inspectedTorrentHistoryIdentityKey = singleIdentityKey
    inspectedTorrentThroughputHistory.reset()

    if let singleID,
      connectionState.isConnected,
      let torrent = torrentsByID[singleID]
    {
      inspectedTorrentThroughputHistory.append(
        timestamp: lastUpdatedAt ?? nowProvider(),
        uploadSpeed: torrent.rateUpload,
        downloadSpeed: torrent.rateDownload
      )
    }
  }

  // MARK: - Update Checking

  var visibleAvailableUpdate: UpdateReleaseInfo? {
    guard case .updateAvailable(let info) = updateCheckState else { return nil }
    guard
      !UpdateSchedulePolicy.isUpdateSuppressed(
        info,
        skippedVersion: skippedUpdateVersion,
        remindLaterUntil: remindLaterUntil,
        now: nowProvider()
      )
    else {
      return nil
    }
    return info
  }

  func presentAvailableUpdateSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .updateCheck
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isUpdateSheetPresented else { return }
    isUpdateSheetPresented = true
    requestMainWindowFocus()
  }

  func skipUpdateVersion(_ version: SemanticVersion) {
    skippedUpdateVersion = version.description
    remindLaterUntil = nil
    isUpdateSheetPresented = false
  }

  func clearSkippedUpdateVersion() {
    skippedUpdateVersion = nil
  }

  func remindAboutUpdateLater(
    duration: TimeInterval = UpdateSchedulePolicy.defaultRemindLaterInterval
  ) {
    remindLaterUntil = nowProvider().addingTimeInterval(max(1, duration))
    isUpdateSheetPresented = false
  }

  func clearExpiredRemindLaterIfNeeded(at date: Date? = nil) {
    let now = date ?? nowProvider()
    if let remindLaterUntil, now >= remindLaterUntil {
      self.remindLaterUntil = nil
    }
  }

  @discardableResult
  func startInAppUpdaterIfNeeded() -> Bool {
    guard let updater = inAppUpdater else {
      isUsingInAppUpdater = false
      canCheckForInAppUpdates = false
      return false
    }
    if isUsingInAppUpdater && updater.isActive {
      return true
    }
    updater.onStateChange = { [weak self] in
      self?.syncInAppUpdaterState()
    }
    updater.automaticallyChecksForUpdates =
      updateCheckFrequency.sparkleAutomaticallyChecksForUpdates(
        autoCheckEnabled: autoCheckForUpdates
      )
    if let interval = updateCheckFrequency.sparkleCheckInterval {
      updater.updateCheckInterval = interval
    }
    guard updater.startIfNeeded() else {
      updater.onStateChange = nil
      inAppUpdater = nil
      isUsingInAppUpdater = false
      canCheckForInAppUpdates = false
      return false
    }
    isUsingInAppUpdater = true
    syncInAppUpdaterState()
    stopBackgroundUpdateChecks()
    if autoCheckForUpdates && updateCheckFrequency == .onLaunch
      && !hasAttemptedLaunchUpdateCheck
    {
      hasAttemptedLaunchUpdateCheck = true
      updater.checkForUpdatesInBackground()
    }
    return true
  }

  private func syncInAppUpdaterState() {
    guard let updater = inAppUpdater, updater.isActive else {
      isUsingInAppUpdater = false
      canCheckForInAppUpdates = false
      return
    }
    isUsingInAppUpdater = true
    canCheckForInAppUpdates = updater.canCheckForUpdates
    if let sparkDate = updater.lastUpdateCheckDate,
      lastUpdateCheckAt.map({ sparkDate > $0 }) ?? true
    {
      lastUpdateCheckAt = sparkDate
    }
  }

  private func syncInAppUpdaterPreferences() {
    guard let updater = inAppUpdater, isUsingInAppUpdater else { return }
    updater.automaticallyChecksForUpdates =
      updateCheckFrequency.sparkleAutomaticallyChecksForUpdates(
        autoCheckEnabled: autoCheckForUpdates
      )
    if let interval = updateCheckFrequency.sparkleCheckInterval {
      updater.updateCheckInterval = interval
    }
  }

  func startBackgroundUpdateChecks(
    launchDelay: Duration = UpdateSchedulePolicy.defaultLaunchCheckDelay,
    periodicInterval: Duration = UpdateSchedulePolicy.defaultPeriodicPollInterval
  ) {
    stopBackgroundUpdateChecks()
    guard !isUsingInAppUpdater, autoCheckForUpdates else { return }
    backgroundUpdateCheckTask = Task { [weak self] in
      try? await Task.sleep(for: launchDelay)
      guard !Task.isCancelled, let self else { return }
      await self.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: true)

      while !Task.isCancelled {
        try? await Task.sleep(for: periodicInterval)
        guard !Task.isCancelled else { break }
        await self.performBackgroundUpdateCheckIfNeeded(isLaunchCheck: false)
      }
    }
  }

  func stopBackgroundUpdateChecks() {
    backgroundUpdateCheckTask?.cancel()
    backgroundUpdateCheckTask = nil
  }

  private func reconcileBackgroundUpdateScheduler() {
    guard backgroundAutomationEnabled, isInteractiveSessionActive else { return }
    if isUsingInAppUpdater {
      stopBackgroundUpdateChecks()
      return
    }
    if autoCheckForUpdates {
      if backgroundUpdateCheckTask == nil {
        startBackgroundUpdateChecks()
      }
    } else {
      stopBackgroundUpdateChecks()
    }
  }

  @discardableResult
  func performBackgroundUpdateCheckIfNeeded(isLaunchCheck: Bool = false) async -> Bool {
    guard !isUsingInAppUpdater else { return false }
    if isLaunchCheck {
      hasAttemptedLaunchUpdateCheck = true
    }
    let now = nowProvider()
    clearExpiredRemindLaterIfNeeded(at: now)
    guard
      updateCheckState != .checking,
      !isBackgroundCheckingForUpdates,
      !isUpdateSheetPresented
    else {
      return false
    }
    guard
      UpdateSchedulePolicy.shouldRunBackgroundCheck(
        autoCheckEnabled: autoCheckForUpdates,
        frequency: updateCheckFrequency,
        lastCheckAt: lastUpdateCheckAt,
        now: now,
        isLaunchCheck: isLaunchCheck
      )
    else {
      return false
    }
    await runUpdateCheck(isManual: false)
    return true
  }

  /// Queries Sparkle or GitHub Releases for a newer version of PurePT.
  func checkForUpdates(presentSheet: Bool = true) async {
    if isUsingInAppUpdater, let inAppUpdater {
      if canCheckForUpdates {
        inAppUpdater.checkForUpdates()
      }
      return
    }
    if presentSheet {
      presentAvailableUpdateSheet()
    }
    if isUpdateCheckInFlight {
      if isBackgroundCheckingForUpdates || updateCheckState != .checking {
        activeUpdateCheckIsManual = true
        updateCheckState = .checking
      }
      await withCheckedContinuation { continuation in
        updateCheckWaiters.append(continuation)
      }
      return
    }
    if updateCheckState == .checking || isBackgroundCheckingForUpdates {
      if isBackgroundCheckingForUpdates {
        activeUpdateCheckIsManual = true
        updateCheckState = .checking
      }
      return
    }
    await runUpdateCheck(isManual: true)
  }

  private func runUpdateCheck(isManual: Bool) async {
    isUpdateCheckInFlight = true
    activeUpdateCheckIsManual = isManual
    if isManual {
      updateCheckState = .checking
    } else {
      isBackgroundCheckingForUpdates = true
    }

    defer {
      isBackgroundCheckingForUpdates = false
      activeUpdateCheckIsManual = false
      isUpdateCheckInFlight = false
      let waiters = updateCheckWaiters
      updateCheckWaiters.removeAll()
      for waiter in waiters {
        waiter.resume()
      }
    }

    do {
      let result = try await updateChecker.checkForUpdates(currentVersion: currentAppVersion)
      let completedAt = nowProvider()
      lastUpdateCheckAt = completedAt
      clearExpiredRemindLaterIfNeeded(at: completedAt)

      switch result {
      case .updateAvailable(let info):
        updateCheckState = .updateAvailable(info)
      case .upToDate(let currentVersion, let latestVersion):
        if let skippedKey = skippedUpdateVersion,
          let skippedSemVer = SemanticVersion(skippedKey),
          skippedSemVer <= currentVersion
        {
          skippedUpdateVersion = nil
        }
        updateCheckState = .upToDate(
          currentVersion: currentVersion,
          latestVersion: latestVersion
        )
      }
    } catch {
      if activeUpdateCheckIsManual {
        updateCheckState = .failed(
          SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        )
      }
    }
  }

  private func resetThroughputHistories() {
    globalThroughputHistory.reset()
    inspectedTorrentThroughputHistory.reset()
    let singleID = selectedTorrentID
    inspectedTorrentHistoryID = singleID
    inspectedTorrentHistoryIdentityKey = singleID.flatMap { torrentsByID[$0]?.stableIdentityKey }
  }

  // MARK: - Feedback & Sanitized Diagnostics

  func buildSanitizedDiagnostics() -> SanitizedDiagnostics {
    let connectionKind: DiagnosticConnectionKind
    let resolvedErrorCategory: DiagnosticErrorCategory
    switch connectionState {
    case .connected:
      connectionKind = .connected
      resolvedErrorCategory = lastRPCErrorCategory
    case .connecting:
      connectionKind = .connecting
      resolvedErrorCategory = lastRPCErrorCategory
    case .disconnected(let message):
      connectionKind = .disconnected
      if lastRPCErrorCategory != .none {
        resolvedErrorCategory = lastRPCErrorCategory
      } else {
        resolvedErrorCategory = DiagnosticErrorCategory.classify(errorMessage: message)
      }
    }

    let input = DiagnosticsInput(
      appVersion: currentAppVersion,
      appBuildNumber: currentAppBuildNumber,
      environment: diagnosticsEnvironmentProvider(),
      profileKind: selectedProfile.isLocal ? .local : .remote,
      engineKind: selectedProfile.engine,
      connectionKind: connectionKind,
      daemonVersion: sessionConfig?.version,
      rpcVersion: sessionConfig?.rpcVersion,
      ptSafeModeEnabled: ptSafeModeEnabled,
      isDaemonPTSafe: sessionConfig?.isPTSafe,
      appearanceMode: appearanceMode,
      torrentViewMode: torrentViewMode,
      cardDensity: cardDensity,
      lastErrorCategory: resolvedErrorCategory,
      fleetSummary: DiagnosticsFleetSummary.from(
        profiles: profiles,
        selectedProfileID: selectedProfileID
      )
    )
    return DiagnosticsBuilder.build(from: input)
  }

  func feedbackIssueURL(
    for kind: FeedbackReportKind,
    includeDiagnosticsInFeatureRequest: Bool = false
  ) -> URL? {
    let diagnostics = buildSanitizedDiagnostics()
    return DiagnosticsBuilder.issueURL(
      for: kind,
      diagnostics: diagnostics,
      includeDiagnosticsInFeatureRequest: includeDiagnosticsInFeatureRequest
    )
  }

  func openFeedbackSheet(kind: FeedbackReportKind) {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .feedback(kind)
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || feedbackSheetKind != nil else { return }
    feedbackSheetKind = kind
    requestMainWindowFocus()
  }

  func openKeyboardShortcutsSheet() {
    if !isMainWindowOpen {
      pendingMainWindowSheet = .keyboardShortcuts
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isKeyboardShortcutsPresented else { return }
    isKeyboardShortcutsPresented = true
    requestMainWindowFocus()
  }

  func toggleKeyboardShortcutsSheet() {
    if isKeyboardShortcutsPresented {
      isKeyboardShortcutsPresented = false
      return
    }
    if !isMainWindowOpen {
      pendingMainWindowSheet = .keyboardShortcuts
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented else { return }
    isKeyboardShortcutsPresented = true
    requestMainWindowFocus()
  }

  @discardableResult
  func copySanitizedDiagnostics() -> Bool {
    let diagnostics = buildSanitizedDiagnostics()
    guard clipboardWriter.copy(diagnostics.formattedSummary) else {
      showNotice(L10n.string("Could not copy diagnostics to the clipboard."), style: .error)
      return false
    }
    showNotice(L10n.string("Copied sanitized diagnostics to clipboard."), style: .success)
    return true
  }

  @discardableResult
  func openFeedbackIssueInBrowser(
    kind: FeedbackReportKind,
    includeDiagnosticsInFeatureRequest: Bool = false
  ) -> Bool {
    guard
      let url = feedbackIssueURL(
        for: kind,
        includeDiagnosticsInFeatureRequest: includeDiagnosticsInFeatureRequest
      ),
      DiagnosticsBuilder.isAllowedIssueURL(url),
      externalURLOpener.open(url)
    else {
      showNotice(
        L10n.string("Could not open GitHub in your browser. You can copy diagnostics instead."),
        style: .error
      )
      return false
    }
    return true
  }

  // MARK: - RSS Watcher

  var isRSSSchedulerRunning: Bool {
    rssPollingTask != nil && !(rssPollingTask?.isCancelled ?? true)
  }

  var canPollAllEnabledRSSFeeds: Bool {
    hasCompletedInitialRSSLoad && !isPollingAllRSSFeeds && rssFeeds.contains(where: \.isEnabled)
  }

  func canPollRSSFeed(id: UUID) -> Bool {
    hasCompletedInitialRSSLoad && !inFlightRSSFeedIDs.contains(id)
  }

  func waitForInitialRSSLoad() async {
    await rssLoadTask?.value
  }

  func setRSSBeforeWriteHookForTesting(_ hook: (@Sendable () -> Void)?) {
    rssFeedStore.setBeforeWriteHookForTesting(hook)
  }

  private func completePreLoadMutationsBeforeFlush() {
    guard let initialRSSLoad, hasPendingRSSSave else { return }
    rssLoadTask?.cancel()
    applyInitialRSSLoadResult(initialRSSLoad.wait())
  }

  private func startInitialRSSLoad(gate: (@Sendable () async -> Void)? = nil) {
    let load = rssFeedStore.startLoadingFeeds()
    initialRSSLoad = load
    rssLoadTask = Task { @MainActor [weak self] in
      if let gate {
        await gate()
      }
      guard !Task.isCancelled else { return }
      let loaded = await load.value()
      guard !Task.isCancelled else { return }
      self?.applyInitialRSSLoadResult(loaded)
    }
  }

  private func applyInitialRSSLoadResult(_ loaded: RSSFeedLoadResult) {
    guard !hasCompletedInitialRSSLoad else { return }
    // A re-add supersedes the credential deletion but must still remove all old rows.
    let deletedIDs = deletedBeforeInitialRSSLoad
    let localFeeds = rssFeeds
    let loadedIDs = Set(loaded.feeds.map(\.id))
    let didDeleteLoadedFeed = !deletedIDs.isDisjoint(with: loadedIDs)
    // Drop pre-load deletions for IDs that did not exist in the loaded archive so Keychain is not
    // touched unnecessarily and corrupt/unreadable files are never overwritten with [].
    for deletedID in deletedIDs
    where !loadedIDs.contains(deletedID) && pendingRSSURLChanges[deletedID]?.pendingURL == nil {
      pendingRSSURLChanges.removeValue(forKey: deletedID)
    }
    var merged = loaded.feeds.filter { !deletedIDs.contains($0.id) }
    for localFeed in localFeeds {
      if let existingIndex = merged.firstIndex(where: { $0.id == localFeed.id }) {
        merged[existingIndex] = localFeed
      } else {
        merged.append(localFeed)
      }
    }
    rssFeeds = merged
    deletedBeforeInitialRSSLoad.removeAll()
    hasCompletedInitialRSSLoad = true
    initialRSSLoad = nil
    rssLoadTask = nil

    if let loadError = loaded.loadErrorMessage {
      showNotice(loadError, style: .warning)
    }
    let needsPersist = !localFeeds.isEmpty || didDeleteLoadedFeed
    if needsPersist {
      persistRSSFeeds()
    } else if pendingRSSURLChanges.isEmpty && lastRSSPersistErrorMessage == nil {
      hasPendingRSSSave = false
    }
  }

  private static func validateRSSEncodable(_ feeds: [RSSFeed]) -> (any Error)? {
    for feed in feeds {
      if let lastFetchedAt = feed.lastFetchedAt,
        !lastFetchedAt.timeIntervalSinceReferenceDate.isFinite
      {
        return EncodingError.invalidValue(
          lastFetchedAt,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "RSS feed lastFetchedAt must be a finite date."
          )
        )
      }
    }
    return nil
  }

  @discardableResult
  private func persistRSSFeeds(rollBackStateOnSyncFailure: Bool = false) -> Bool {
    let previousGeneration = rssPersistGeneration
    let previousHasPending = hasPendingRSSSave
    let generation = previousGeneration &+ 1
    rssPersistGeneration = generation
    hasPendingRSSSave = true
    do {
      let snapshot = rssFeeds
      if let error = Self.validateRSSEncodable(snapshot) {
        throw error
      }
      guard hasCompletedInitialRSSLoad else { return true }
      // The coalescing writer needs the full set of outstanding changes for this snapshot.
      pendingRSSWriteGeneration = generation
      try rssFeedStore.enqueueSaveFeeds(snapshot, urlChanges: pendingRSSURLChanges) {
        [weak self] result in
        if Thread.isMainThread {
          MainActor.assumeIsolated {
            self?.handleRSSPersistCompletion(result, generation: generation)
          }
        } else {
          Task { @MainActor [weak self] in
            self?.handleRSSPersistCompletion(result, generation: generation)
          }
        }
      }
      return true
    } catch {
      if pendingRSSWriteGeneration == generation {
        pendingRSSWriteGeneration = nil
      }
      if rollBackStateOnSyncFailure {
        rssPersistGeneration = previousGeneration
        hasPendingRSSSave = previousHasPending
        showNotice(
          L10n.format(
            "Could not save RSS feeds: %@",
            SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          ),
          style: .error
        )
      } else {
        recordRSSPersistFailure(error)
      }
      return false
    }
  }

  private func handleRSSPersistCompletion(
    _ result: Result<Void, any Error>,
    generation: UInt64
  ) {
    pendingRSSURLChanges = pendingRSSURLChanges.filter { !$0.value.isCommitted }
    guard pendingRSSWriteGeneration == generation else { return }
    pendingRSSWriteGeneration = nil
    guard generation == rssPersistGeneration else { return }
    switch result {
    case .success:
      hasPendingRSSSave = false
      lastRSSPersistErrorMessage = nil
    case .failure(let error):
      recordRSSPersistFailure(error)
    }
  }

  private func recordRSSPersistFailure(_ error: any Error) {
    let redactedDetail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
    lastRSSPersistErrorMessage = redactedDetail
    hasPendingRSSSave = true
    showNotice(
      L10n.format("Could not save RSS feeds: %@", redactedDetail),
      style: .error
    )
  }

  @discardableResult
  func retryRSSFeedSave() -> Bool {
    persistRSSFeeds()
  }

  @discardableResult
  func saveRSSFeed(_ feed: RSSFeed, rawURL: String?) -> Bool {
    var updated = feed
    updated.pollIntervalMinutes = RSSFeed.clampPollInterval(feed.pollIntervalMinutes)

    let trimmedURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let existingIndex = rssFeeds.firstIndex(where: { $0.id == updated.id })
    let previousFeed = existingIndex.map { rssFeeds[$0] }
    let previousURLRevision = rssFeedURLRevisions[updated.id]
    let previousPreviewItems = rssPreviewItemsByFeedID[updated.id]
    let previousURLChange = pendingRSSURLChanges[updated.id]

    if !trimmedURL.isEmpty {
      switch RSSFeedStore.validateFeedURL(trimmedURL) {
      case .success:
        let currentURL: String?
        if let pending = previousURLChange?.pendingURL {
          currentURL = pending
        } else if existingIndex != nil {
          do {
            currentURL = try rssFeedStore.loadFeedURL(for: updated.id)
          } catch {
            showNotice(
              L10n.format(
                "Could not read RSS feed URL from Keychain: %@",
                SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
              ),
              style: .warning
            )
            currentURL = nil
          }
        } else {
          currentURL = nil
        }
        // Canonically equivalent strings can produce different percent-encoded requests.
        let urlChanged =
          existingIndex == nil || currentURL?.utf8.elementsEqual(trimmedURL.utf8) != true
        updated.redactedURLPreview = SensitiveTextRedactor.redactTrackerURL(trimmedURL)
        pendingRSSURLChanges[updated.id] = RSSFeedStore.URLChange(replacement: trimmedURL)
        if urlChanged {
          rssFeedURLRevisions[updated.id] = UUID()
          rssPreviewItemsByFeedID.removeValue(forKey: updated.id)
        }
      case .failure(let validationError):
        let detail = validationError.errorDescription ?? validationError.localizedDescription
        showNotice(
          SensitiveTextRedactor.redactSensitiveText(detail),
          style: .error
        )
        return false
      }
    } else if existingIndex == nil {
      showNotice(
        RSSFeedURLValidationError.emptyURL.errorDescription ?? "RSS feed URL cannot be empty.",
        style: .error
      )
      return false
    } else if let existingIndex {
      updated.redactedURLPreview = rssFeeds[existingIndex].redactedURLPreview
    }

    let trimmedName = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedName.isEmpty {
      if let host = URL(string: trimmedURL)?.host, !host.isEmpty {
        updated.name = host
      } else if !updated.redactedURLPreview.isEmpty {
        updated.name = updated.redactedURLPreview
      } else {
        updated.name = L10n.string("RSS Feed")
      }
    } else {
      updated.name = trimmedName
    }

    if let existingIndex {
      rssFeeds[existingIndex] = updated
    } else {
      rssFeeds.append(updated)
    }
    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      if let existingIndex, let previousFeed {
        rssFeeds[existingIndex] = previousFeed
      } else {
        rssFeeds.removeAll { $0.id == updated.id }
      }
      rssFeedURLRevisions[updated.id] = previousURLRevision
      rssPreviewItemsByFeedID[updated.id] = previousPreviewItems
      pendingRSSURLChanges[updated.id] = previousURLChange
      return false
    }
    return true
  }

  func deleteRSSFeed(id: UUID) {
    guard !hasCompletedInitialRSSLoad || rssFeeds.contains(where: { $0.id == id }) else { return }
    // A decoded list can contain multiple rows sharing this credential.
    let previousFeeds = rssFeeds
    rssFeeds.removeAll { $0.id == id }
    let previousRevision = rssFeedURLRevisions.removeValue(forKey: id)
    let previousPreview = rssPreviewItemsByFeedID.removeValue(forKey: id)
    let wasInFlight = inFlightRSSFeedIDs.remove(id) != nil
    let previousURLChange = pendingRSSURLChanges[id]
    pendingRSSURLChanges[id] = RSSFeedStore.URLChange(replacement: nil)

    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      rssFeeds = previousFeeds
      if let previousRevision {
        rssFeedURLRevisions[id] = previousRevision
      }
      if let previousPreview {
        rssPreviewItemsByFeedID[id] = previousPreview
      }
      if wasInFlight {
        inFlightRSSFeedIDs.insert(id)
      }
      pendingRSSURLChanges[id] = previousURLChange
      return
    }
    if !hasCompletedInitialRSSLoad {
      deletedBeforeInitialRSSLoad.insert(id)
    }
  }

  func hasPendingRSSURLReplacement(for feedID: UUID) -> Bool {
    pendingRSSURLChanges[feedID]?.pendingURL != nil
  }

  func loadRSSFeedURL(for feedID: UUID) -> String? {
    if let pending = pendingRSSURLChanges[feedID]?.pendingURL {
      return pending
    }
    do {
      return try rssFeedStore.loadFeedURL(for: feedID)
    } catch {
      showNotice(
        L10n.format(
          "Could not read RSS feed URL from Keychain: %@",
          SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        ),
        style: .error
      )
      return nil
    }
  }

  @discardableResult
  func saveRSSRule(_ rule: RSSFilterRule, forFeedID feedID: UUID) -> Bool {
    if let validationError = RSSRuleEngine.validateRule(rule) {
      showNotice(
        validationError.errorDescription ?? validationError.localizedDescription,
        style: .error
      )
      return false
    }
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return false }

    var normalized = rule
    normalized.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if let dir = rule.downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
      normalized.downloadDir = dir
    } else {
      normalized.downloadDir = nil
    }
    normalized.labels = TorrentLabelUtility.normalizeList(rule.labels)

    let previousRules = rssFeeds[feedIndex].rules
    if let ruleIndex = rssFeeds[feedIndex].rules.firstIndex(where: { $0.id == normalized.id }) {
      rssFeeds[feedIndex].rules[ruleIndex] = normalized
    } else {
      rssFeeds[feedIndex].rules.append(normalized)
    }
    guard persistRSSFeeds(rollBackStateOnSyncFailure: true) else {
      if let currentIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[currentIndex].rules = previousRules
      }
      return false
    }
    return true
  }

  func deleteRSSRule(id ruleID: UUID, fromFeedID feedID: UUID) {
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return }
    rssFeeds[feedIndex].rules.removeAll { $0.id == ruleID }
    persistRSSFeeds()
  }

  func moveRSSRule(id ruleID: UUID, offset: Int, inFeedID feedID: UUID) {
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return }
    var rules = rssFeeds[feedIndex].rules
    guard let currentIndex = rules.firstIndex(where: { $0.id == ruleID }) else { return }
    let targetIndex = min(max(0, currentIndex + offset), rules.count - 1)
    guard targetIndex != currentIndex else { return }
    let rule = rules.remove(at: currentIndex)
    rules.insert(rule, at: targetIndex)
    rssFeeds[feedIndex].rules = rules
    persistRSSFeeds()
  }

  func markAllRSSItemsSeen(forFeedID feedID: UUID) {
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }),
      let items = rssPreviewItemsByFeedID[feedID],
      !items.isEmpty
    else {
      return
    }
    rssFeeds[feedIndex].markSeenKeys(items.map(\.id))
    rssFeeds[feedIndex].hasCompletedInitialBaseline = true
    persistRSSFeeds()
  }

  func clearRSSPreviewCache() {
    rssPreviewItemsByFeedID.removeAll()
  }

  func rssItemEvaluations(forFeedID feedID: UUID) -> [RSSItemEvaluation] {
    guard let feed = rssFeeds.first(where: { $0.id == feedID }) else { return [] }
    let items = rssPreviewItemsByFeedID[feedID] ?? []
    return RSSRuleEngine.evaluateItems(
      items,
      rules: feed.rules,
      seenKeys: Set(feed.seenItemKeys)
    )
  }

  @discardableResult
  func testFetchRSSFeed(id feedID: UUID) async -> [RSSFeedItem] {
    guard !inFlightRSSFeedIDs.contains(feedID) else {
      return rssPreviewItemsByFeedID[feedID] ?? []
    }
    inFlightRSSFeedIDs.insert(feedID)
    defer { inFlightRSSFeedIDs.remove(feedID) }

    let urlRevision = rssFeedURLRevisions[feedID]
    do {
      let parsed = try await fetchParsedRSSFeed(id: feedID)
      guard urlRevision == rssFeedURLRevisions[feedID] else { return [] }
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssPreviewItemsByFeedID[feedID] = parsed.items
        rssFeeds[feedIndex].lastFetchedAt = nowProvider()
        rssFeeds[feedIndex].lastErrorMessage = nil
        persistRSSFeeds()
      }
      return parsed.items
    } catch {
      guard urlRevision == rssFeedURLRevisions[feedID] else { return [] }
      let detail = redactedRSSErrorMessage(error)
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].lastErrorMessage = detail
        persistRSSFeeds()
      }
      showNotice(detail, style: .error)
      return rssPreviewItemsByFeedID[feedID] ?? []
    }
  }

  @MainActor
  final class RSSCompiledRuleCache {
    private(set) var cachedRules: [RSSFilterRule]?
    private(set) var cachedCompiled: [CompiledRSSRule] = []
    private(set) var compileCountForTesting = 0

    func cachedCompiledRules(for rules: [RSSFilterRule]) -> [CompiledRSSRule]? {
      cachedRules == rules ? cachedCompiled : nil
    }

    func compiledRules(for rules: [RSSFilterRule]) -> [CompiledRSSRule] {
      if let existing = cachedCompiledRules(for: rules) {
        return existing
      }
      let compiled = RSSRuleEngine.compileRules(rules)
      cachedRules = rules
      cachedCompiled = compiled
      compileCountForTesting += 1
      return compiled
    }

    func update(rules: [RSSFilterRule], compiled: [CompiledRSSRule]) {
      cachedRules = rules
      cachedCompiled = compiled
      compileCountForTesting += 1
    }
  }

  static func evaluateRSSItemsOffMainActor(
    items: [RSSFeedItem],
    rules: [RSSFilterRule],
    seenKeys: Set<String>,
    onEvaluated: (@Sendable () -> Void)? = nil
  ) async -> (evaluations: [RSSItemEvaluation], compiledRules: [CompiledRSSRule]) {
    let work = Task.detached(priority: .userInitiated) {
      onEvaluated?()
      let compiled = RSSRuleEngine.compileRules(rules)
      let evaluations = RSSRuleEngine.evaluateItems(
        items,
        compiledRules: compiled,
        seenKeys: seenKeys
      )
      return (evaluations, compiled)
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  static func resolveRSSCurrentRuleOffMainActor(
    for item: RSSFeedItem,
    rules: [RSSFilterRule],
    cachedCompiled: [CompiledRSSRule]?,
    onEvaluated: (@Sendable () -> Void)? = nil
  ) async -> (winner: RSSFilterRule?, compiledRules: [CompiledRSSRule]) {
    let work = Task.detached(priority: .userInitiated) {
      onEvaluated?()
      let compiled = cachedCompiled ?? RSSRuleEngine.compileRules(rules)
      let winner = RSSRuleEngine.firstMatchingRule(for: item, inCompiled: compiled)
      return (winner, compiled)
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }

  private enum RSSCurrentRuleCheck {
    case staleFeed
    case revoked
    case matched(RSSFilterRule, RSSFeed)
  }

  private static func ruleMatchesOriginalOptions(
    _ winner: RSSFilterRule,
    original: RSSFilterRule
  ) -> Bool {
    winner.id == original.id
      && winner.downloadDir == original.downloadDir
      && winner.labels == original.labels
      && winner.addPaused == original.addPaused
  }

  private struct RSSImport {
    let profile: ServerProfile
    let epoch: Int
    let feed: RSSFeed
    let urlRevision: UUID?
    let isManual: Bool
    let compiledRuleCache = RSSCompiledRuleCache()

    @MainActor
    func currentRule(
      for item: RSSFeedItem, matching original: RSSFilterRule, in currentFeed: RSSFeed
    ) -> RSSFilterRule? {
      guard currentFeed.rules != feed.rules else { return original }
      // A rename is harmless if the same rule still wins with the same add options.
      let compiled = compiledRuleCache.compiledRules(for: currentFeed.rules)
      guard let winner = RSSRuleEngine.firstMatchingRule(for: item, inCompiled: compiled),
        AppState.ruleMatchesOriginalOptions(winner, original: original)
      else { return nil }
      return winner
    }
  }

  private func currentRuleOffMainActor(
    for item: RSSFeedItem,
    matching original: RSSFilterRule,
    source: RSSImport
  ) async -> RSSCurrentRuleCheck {
    while true {
      guard let feed = currentRSSFeed(for: source) else { return .staleFeed }
      guard feed.rules != source.feed.rules else { return .matched(original, feed) }
      let rulesSnapshot = feed.rules
      let cachedCompiled = source.compiledRuleCache.cachedCompiledRules(for: rulesSnapshot)
      let (winner, compiled) = await Self.resolveRSSCurrentRuleOffMainActor(
        for: item,
        rules: rulesSnapshot,
        cachedCompiled: cachedCompiled
      )
      if cachedCompiled == nil,
        source.compiledRuleCache.cachedCompiledRules(for: rulesSnapshot) == nil
      {
        source.compiledRuleCache.update(rules: rulesSnapshot, compiled: compiled)
      }
      guard let recheckedFeed = currentRSSFeed(for: source) else { return .staleFeed }
      if recheckedFeed.rules != rulesSnapshot {
        continue
      }
      guard let winner, Self.ruleMatchesOriginalOptions(winner, original: original) else {
        return .revoked
      }
      return .matched(winner, recheckedFeed)
    }
  }

  private func currentRSSFeed(for source: RSSImport) -> RSSFeed? {
    guard !Task.isCancelled, connectionEpoch == source.epoch,
      selectedProfileID == source.profile.id, selectedProfile.matchesEndpoint(of: source.profile),
      let feed = rssFeeds.first(where: { $0.id == source.feed.id }),
      rssFeedURLRevisions[feed.id] == source.urlRevision,
      // Only polls that started with scheduling enabled depend on it staying enabled.
      source.isManual || !source.feed.isEnabled || feed.isEnabled
    else { return nil }
    return feed
  }

  @discardableResult
  func pollRSSFeed(id feedID: UUID, enabledOnly: Bool = false) async -> RSSFeedPollResult? {
    guard canPollRSSFeed(id: feedID) else { return nil }
    // A one-off Poll & Auto-Add still uses the feed's rules when scheduling is off.
    guard let initialFeed = rssFeeds.first(where: { $0.id == feedID }),
      !enabledOnly || initialFeed.isEnabled
    else { return nil }
    let source = RSSImport(
      profile: selectedProfile, epoch: connectionEpoch, feed: initialFeed,
      urlRevision: rssFeedURLRevisions[feedID], isManual: false
    )
    inFlightRSSFeedIDs.insert(feedID)
    defer { inFlightRSSFeedIDs.remove(feedID) }

    let parsed: RSSParsedFeed
    do {
      parsed = try await fetchParsedRSSFeed(id: feedID)
      guard currentRSSFeed(for: source) != nil else { return nil }
      if isRSSManagerPresented {
        rssPreviewItemsByFeedID[feedID] = parsed.items
      }
    } catch {
      guard currentRSSFeed(for: source) != nil else { return nil }
      let detail = redactedRSSErrorMessage(error)
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].lastErrorMessage = detail
        persistRSSFeeds()
      }
      showNotice(detail, style: .error)
      return nil
    }

    // Mark All Seen can complete the baseline while the feed request is in flight.
    guard let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) else { return nil }
    if !rssFeeds[feedIndex].hasCompletedInitialBaseline {
      rssFeeds[feedIndex].markSeenKeys(parsed.items.map(\.id))
      rssFeeds[feedIndex].hasCompletedInitialBaseline = true
      rssFeeds[feedIndex].lastFetchedAt = nowProvider()
      rssFeeds[feedIndex].lastErrorMessage = nil
      persistRSSFeeds()
      return RSSFeedPollResult(
        feedID: feedID,
        fetchedCount: parsed.items.count,
        matchedCount: 0,
        addedCount: 0,
        duplicateCount: 0,
        blockedCount: 0,
        failedCount: 0
      )
    }

    let initialRules = initialFeed.rules
    let seenKeys = Set(rssFeeds[feedIndex].seenItemKeys)
    let (evaluations, initialCompiledRules) = await Self.evaluateRSSItemsOffMainActor(
      items: parsed.items,
      rules: initialRules,
      seenKeys: seenKeys
    )
    source.compiledRuleCache.update(rules: initialRules, compiled: initialCompiledRules)
    guard currentRSSFeed(for: source) != nil else { return nil }

    var matchedCount = 0
    var hadRevokedMatch = false
    var addedCount = 0
    var duplicateCount = 0
    var blockedCount = 0
    var failedCount = 0
    var lastItemError: String?
    var notificationPayloads: [AppNotificationPayload] = []

    for evaluation in evaluations {
      guard !evaluation.isSeen, let rule = evaluation.matchedRule else {
        guard currentRSSFeed(for: source) != nil else { return nil }
        continue
      }
      let preCheck = await currentRuleOffMainActor(
        for: evaluation.item, matching: rule, source: source
      )
      switch preCheck {
      case .staleFeed:
        return nil
      case .revoked:
        continue
      case .matched:
        break
      }

      let outcome = await addRSSItem(
        source: source, item: evaluation.item, rule: rule
      )
      let postCheck = await currentRuleOffMainActor(
        for: evaluation.item, matching: rule, source: source
      )
      let winner: RSSFilterRule
      let updatedFeed: RSSFeed
      switch postCheck {
      case .staleFeed:
        return nil
      case .revoked:
        hadRevokedMatch = true
        continue
      case .matched(let matchedRule, let matchedFeed):
        winner = matchedRule
        updatedFeed = matchedFeed
      }
      matchedCount += 1
      switch outcome {
      case .obsolete:
        continue
      case .added(let torrentName):
        addedCount += 1
        if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
          rssFeeds[feedIndex].recordSeenKey(evaluation.item.id)
        }
        if let payload = NotificationEventTracker.rssAutoAddedPayload(
          torrentName: torrentName,
          feedName: updatedFeed.name,
          ruleName: winner.name,
          settings: notificationSettings
        ) {
          notificationPayloads.append(payload)
        }
      case .duplicate:
        duplicateCount += 1
        if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
          rssFeeds[feedIndex].recordSeenKey(evaluation.item.id)
        }
      case .disconnected(let detail):
        lastItemError = detail
      case .blockedByPTSafeMode(let detail):
        blockedCount += 1
        lastItemError = detail
      case .failed(let detail):
        failedCount += 1
        lastItemError = detail
      }
    }

    // Preserve the empty result for a fully revoked poll without losing other matches.
    guard currentRSSFeed(for: source) != nil, !hadRevokedMatch || matchedCount > 0 else {
      return nil
    }

    if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
      rssFeeds[feedIndex].lastFetchedAt = nowProvider()
      rssFeeds[feedIndex].lastErrorMessage = lastItemError
      persistRSSFeeds()
    }

    if addedCount > 0 {
      refreshGeneration += 1
      await refresh(forceSessionFetch: false)
    }

    if blockedCount > 0 {
      showNotice(
        L10n.format("RSS held %lld item(s) until PT Safe Mode is verified.", Int64(blockedCount)),
        style: .warning
      )
    }

    if !notificationPayloads.isEmpty {
      await deliverNotifications(notificationPayloads)
    }

    return RSSFeedPollResult(
      feedID: feedID,
      fetchedCount: parsed.items.count,
      matchedCount: matchedCount,
      addedCount: addedCount,
      duplicateCount: duplicateCount,
      blockedCount: blockedCount,
      failedCount: failedCount
    )
  }

  func pollAllEnabledRSSFeeds(dueOnly: Bool = false) async {
    guard canPollAllEnabledRSSFeeds else { return }
    isPollingAllRSSFeeds = true
    defer { isPollingAllRSSFeeds = false }

    let now = nowProvider()
    let targetFeedIDs = rssFeeds.compactMap { feed -> UUID? in
      guard feed.isEnabled else { return nil }
      if dueOnly, let lastFetchedAt = feed.lastFetchedAt {
        let interval = TimeInterval(RSSFeed.clampPollInterval(feed.pollIntervalMinutes) * 60)
        if now.timeIntervalSince(lastFetchedAt) < interval {
          return nil
        }
      }
      return feed.id
    }

    for feedID in targetFeedIDs {
      if Task.isCancelled { break }
      _ = await pollRSSFeed(id: feedID, enabledOnly: true)
    }
  }

  @discardableResult
  func addRSSItemNow(
    feedID: UUID,
    item: RSSFeedItem,
    matchedRule: RSSFilterRule?
  ) async -> Bool {
    guard let feed = rssFeeds.first(where: { $0.id == feedID }) else { return false }
    let source = RSSImport(
      profile: selectedProfile, epoch: connectionEpoch, feed: feed,
      urlRevision: rssFeedURLRevisions[feedID], isManual: true
    )
    let outcome = await addRSSItem(source: source, item: item, rule: matchedRule)
    guard currentRSSFeed(for: source) != nil else { return false }
    switch outcome {
    case .obsolete:
      return false
    case .added, .duplicate:
      if let feedIndex = rssFeeds.firstIndex(where: { $0.id == feedID }) {
        rssFeeds[feedIndex].recordSeenKey(item.id)
        persistRSSFeeds()
      }
      return true
    case .disconnected(let detail), .blockedByPTSafeMode(let detail), .failed(let detail):
      showNotice(detail, style: .warning)
      return false
    }
  }

  private enum RSSAddItemOutcome {
    case obsolete
    case added(torrentName: String)
    case duplicate
    case disconnected(String)
    case blockedByPTSafeMode(String)
    case failed(String)
  }

  private func addRSSItem(
    source: RSSImport,
    item: RSSFeedItem,
    rule: RSSFilterRule?
  ) async -> RSSAddItemOutcome {
    @MainActor func currentFeedForItem() -> RSSFeed? {
      guard let feed = currentRSSFeed(for: source) else { return nil }
      if source.isManual { return feed }
      guard let rule, source.currentRule(for: item, matching: rule, in: feed) != nil else {
        return nil
      }
      return feed
    }

    // Seen state gates new attempts, but must not interrupt finalization of an accepted add.
    @MainActor func isCurrent() -> Bool {
      currentFeedForItem() != nil
    }

    let paused = rule?.addPaused ?? false
    @MainActor func preparationFailure() -> RSSAddItemOutcome? {
      guard let feed = currentFeedForItem(),
        source.isManual || !feed.seenItemKeys.contains(item.id)
      else { return .obsolete }
      guard connectionState.isConnected else {
        return .disconnected(
          L10n.format(
            "RSS skipped %@ because daemon is disconnected.",
            SensitiveTextRedactor.redactSensitiveText(item.title)
          )
        )
      }
      return nil
    }

    func blockedBySafeMode() -> RSSAddItemOutcome {
      .blockedByPTSafeMode(
        L10n.format(
          "RSS held %@ until PT Safe Mode is verified.",
          SensitiveTextRedactor.redactSensitiveText(item.title)
        )
      )
    }

    // Both backends throw CancellationError on a rejected attempt. Keep the reason from
    // that attempt even if the connection changes again before the error reaches us.
    var rejection: RSSAddItemOutcome?
    let canSubmit: TorrentAddCheck = { @MainActor in
      rejection = preparationFailure()
      if rejection == nil, !paused, !self.isDaemonVerifiedPTSafeForAutoAdd {
        rejection = blockedBySafeMode()
      }
      return rejection == nil
    }

    func recheckRuleOffMainActor() async -> RSSAddItemOutcome? {
      guard !source.isManual, let rule else { return nil }
      switch await currentRuleOffMainActor(for: item, matching: rule, source: source) {
      case .matched:
        return nil
      case .staleFeed, .revoked:
        return .obsolete
      }
    }

    if let failure = preparationFailure() { return failure }
    if !source.isManual, !paused, ptSafeModeEnabled {
      if sessionConfig?.isPTSafe != true {
        await enforcePTSafeModeIfNeeded(announceIfChanged: false)
        if let obsolete = await recheckRuleOffMainActor() { return obsolete }
        if let failure = preparationFailure() { return failure }
      }
      guard isDaemonVerifiedPTSafeForAutoAdd else { return blockedBySafeMode() }
    }

    guard let rawDownloadURL = item.downloadURL,
      let downloadURL = URL(string: rawDownloadURL),
      let scheme = downloadURL.scheme?.lowercased(),
      scheme == "http" || scheme == "https" || scheme == "magnet"
    else {
      return .failed(
        L10n.format(
          "RSS item has no valid download URL: %@",
          SensitiveTextRedactor.redactSensitiveText(item.title)
        )
      )
    }

    let trimmedDir = rule?.downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let targetDir = (trimmedDir?.isEmpty == false) ? trimmedDir : sessionConfig?.downloadDir
    let labels = rule?.labels ?? []

    do {
      let result: AddTorrentResult
      if scheme == "magnet" {
        result = try await addTorrent(
          filenameOrMagnet: rawDownloadURL,
          downloadDir: targetDir,
          paused: paused,
          labels: labels,
          refreshAfterAdd: source.isManual,
          showSafetyWarning: false,
          canSubmit: canSubmit,
          isCurrent: isCurrent
        )
      } else {
        let metadata = try await rssFeedFetcher.downloadTorrentMetadata(url: downloadURL)
        if let obsolete = await recheckRuleOffMainActor() { return obsolete }
        if let failure = preparationFailure() { return failure }
        result = try await addTorrent(
          metainfoBase64: metadata.metainfoBase64,
          downloadDir: targetDir,
          paused: paused,
          labels: labels,
          refreshAfterAdd: source.isManual,
          showSafetyWarning: false,
          canSubmit: canSubmit,
          isCurrent: isCurrent
        )
      }
      return result.isDuplicate
        ? .duplicate : .added(torrentName: SensitiveTextRedactor.redactSensitiveText(result.name))
    } catch is CancellationError {
      return rejection ?? .obsolete
    } catch is PTSafeModeGuardError {
      return preparationFailure() ?? blockedBySafeMode()
    } catch {
      let detail = redactedRSSErrorMessage(error)
      return .failed(
        L10n.format(
          "RSS failed to add %@ (%@): %@",
          SensitiveTextRedactor.redactSensitiveText(item.title),
          SensitiveTextRedactor.redactSensitiveText(source.feed.name),
          detail
        )
      )
    }
  }

  private func fetchParsedRSSFeed(id feedID: UUID) async throws -> RSSParsedFeed {
    let storedURL: String?
    if let pending = pendingRSSURLChanges[feedID]?.pendingURL {
      storedURL = pending
    } else {
      storedURL = try rssFeedStore.loadFeedURL(for: feedID)
    }
    guard let rawURL = storedURL,
      !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw RSSFeedStoreError.missingFeedURL
    }
    switch RSSFeedStore.validateFeedURL(rawURL) {
    case .success(let url):
      return try await rssFeedFetcher.fetchFeed(url: url)
    case .failure(let validationError):
      throw RSSFeedStoreError.invalidURL(validationError)
    }
  }

  private func redactedRSSErrorMessage(_ error: Error) -> String {
    let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }

  private func startRSSPollingScheduler() {
    rssPollingTask?.cancel()
    rssPollingTask = Task { [weak self] in
      if let self {
        await self.waitForInitialRSSLoad()
      }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(60))
        guard !Task.isCancelled, let self else { break }
        await self.pollAllEnabledRSSFeeds(dueOnly: true)
      }
    }
  }

  private func recordRPCError(_ error: Error) {
    lastRPCErrorCategory = DiagnosticErrorCategory.classify(error)
  }

  // MARK: - Fleet Overview & Cross-Server Search

  var backendCapabilities: BackendCapabilities {
    selectedProfile.capabilities
  }

  private func rebuildProfilesByID() {
    profilesByID = Dictionary(
      profiles.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private func makeActiveServerTelemetry() -> FleetServerTelemetry {
    let profile = selectedProfile
    let isConnected = connectionState.isConnected
    let errorCount =
      cachedDerivedSummary?.errorCount ?? torrents.reduce(0) { $0 + ($1.hasError ? 1 : 0) }
    let lastError = connectionState.errorMessage
    let isPTSafe = sessionConfig?.isPTSafe
    let unsafeProtocols = sessionConfig?.unsafeProtocols ?? []
    let health = FleetServerSnapshot.deriveHealth(
      isMonitoringEnabled: true,
      isConnected: isConnected,
      isPTSafe: isPTSafe,
      errorTorrentCount: errorCount,
      lastErrorMessage: lastError
    )
    return FleetServerTelemetry(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      engine: profile.engine,
      isSelected: true,
      isMonitoringEnabled: true,
      health: health,
      isConnected: isConnected,
      downloadSpeed: sessionStats?.downloadSpeed ?? 0,
      uploadSpeed: sessionStats?.uploadSpeed ?? 0,
      activeTorrentCount: sessionStats?.activeTorrentCount ?? 0,
      totalTorrentCount: max(sessionStats?.torrentCount ?? 0, torrents.count),
      errorTorrentCount: errorCount,
      isPTSafe: isPTSafe,
      unsafeProtocols: unsafeProtocols,
      lastErrorMessage: lastError,
      lastUpdatedAt: lastSuccessfulRefreshAt
    )
  }

  private func syncFleetTelemetryCaches() {
    let nextTelemetry = makeActiveServerTelemetry()
    if nextTelemetry != activeServerTelemetry {
      activeServerTelemetry = nextTelemetry
    }

    var connectedCount = 0
    var monitoredCount = 0
    for profile in profiles {
      if profile.id == selectedProfileID {
        monitoredCount += 1
        if nextTelemetry.isConnected {
          connectedCount += 1
        }
      } else if profile.fleetMonitoringEnabled {
        monitoredCount += 1
        if backgroundFleetSnapshots[profile.id]?.isConnected == true {
          connectedCount += 1
        }
      }
    }
    let nextCounts = FleetConnectionCounts(
      connectedServerCount: connectedCount,
      totalServerCount: profiles.count,
      monitoredServerCount: monitoredCount
    )
    if nextCounts != fleetConnectionCounts {
      fleetConnectionCounts = nextCounts
    }
  }

  private func invalidateActiveFleetSummaries() {
    cachedActiveFleetSummaries = nil
    activeFleetSummariesGeneration &+= 1
  }

  private func resolvedActiveFleetSummaries() -> [FleetTorrentSummary] {
    if let cached = cachedActiveFleetSummaries {
      return cached
    }
    let summaries = torrents.map(FleetTorrentSummary.init(torrent:))
    cachedActiveFleetSummaries = summaries
    activeFleetSummaryBuildCountForTesting += 1
    return summaries
  }

  var activeServerFleetSnapshot: FleetServerSnapshot {
    let telemetry = activeServerTelemetry
    return FleetServerSnapshot(
      id: telemetry.id,
      profileName: telemetry.profileName,
      displayAddress: telemetry.displayAddress,
      engine: telemetry.engine,
      isSelected: telemetry.isSelected,
      isMonitoringEnabled: telemetry.isMonitoringEnabled,
      health: telemetry.health,
      isConnected: telemetry.isConnected,
      downloadSpeed: telemetry.downloadSpeed,
      uploadSpeed: telemetry.uploadSpeed,
      activeTorrentCount: telemetry.activeTorrentCount,
      totalTorrentCount: telemetry.totalTorrentCount,
      errorTorrentCount: telemetry.errorTorrentCount,
      isPTSafe: telemetry.isPTSafe,
      unsafeProtocols: telemetry.unsafeProtocols,
      lastErrorMessage: telemetry.lastErrorMessage,
      lastUpdatedAt: telemetry.lastUpdatedAt,
      torrentSummaries: resolvedActiveFleetSummaries()
    )
  }

  var fleetSnapshots: [FleetServerSnapshot] {
    profiles.map { profile in
      if profile.id == selectedProfileID {
        return activeServerFleetSnapshot
      }
      if !profile.fleetMonitoringEnabled {
        return FleetServerSnapshot.unmonitored(for: profile, isSelected: false)
      }
      if let cached = backgroundFleetSnapshots[profile.id] {
        return cached
      }
      return FleetServerSnapshot.connecting(for: profile, isSelected: false)
    }
  }

  func fleetSnapshot(for profileID: UUID) -> FleetServerSnapshot? {
    if profileID == selectedProfileID {
      return activeServerFleetSnapshot
    }
    guard let profile = profilesByID[profileID] else { return nil }
    if !profile.fleetMonitoringEnabled {
      return FleetServerSnapshot.unmonitored(for: profile, isSelected: false)
    }
    if let cached = backgroundFleetSnapshots[profileID] {
      return cached
    }
    return FleetServerSnapshot.connecting(for: profile, isSelected: false)
  }

  func fleetTelemetry(for profileID: UUID) -> FleetServerTelemetry? {
    if profileID == selectedProfileID {
      return activeServerTelemetry
    }
    guard let profile = profilesByID[profileID] else { return nil }
    if !profile.fleetMonitoringEnabled {
      return FleetServerTelemetry.unmonitored(for: profile, isSelected: false)
    }
    if let cached = backgroundFleetSnapshots[profileID] {
      return FleetServerTelemetry(snapshot: cached)
    }
    return FleetServerTelemetry.connecting(for: profile, isSelected: false)
  }

  var fleetTelemetryList: [FleetServerTelemetry] {
    profiles.compactMap { fleetTelemetry(for: $0.id) }
  }

  var fleetAggregate: FleetAggregateSummary {
    FleetAggregateSummary.aggregate(from: fleetTelemetryList)
  }

  var hasMonitoredBackgroundServers: Bool {
    profiles.contains { $0.id != selectedProfileID && $0.fleetMonitoringEnabled }
  }

  struct FleetSearchInput: Sendable {
    let revision: UInt64
    let summariesGeneration: UInt64
    let localeIdentifier: String
    let activeProfileID: UUID
    let activeProfileIndex: Int?
    let activeTelemetry: FleetServerTelemetry
    let activeTorrents: [Torrent]?
    let activeSummaries: [FleetTorrentSummary]?
    let otherSnapshots: [FleetServerSnapshot]
    let telemetryList: [FleetServerTelemetry]
    let aggregate: FleetAggregateSummary
    let profileCount: Int
  }

  func makeFleetSearchInput(serverFilterID: UUID? = nil) -> FleetSearchInput {
    let activeTelemetry = activeServerTelemetry
    var activeProfileIndex: Int?
    var otherSnapshots: [FleetServerSnapshot] = []
    otherSnapshots.reserveCapacity(max(0, profiles.count - 1))

    for (index, profile) in profiles.enumerated() {
      if profile.id == selectedProfileID {
        activeProfileIndex = index
        continue
      }
      if !profile.fleetMonitoringEnabled {
        otherSnapshots.append(FleetServerSnapshot.unmonitored(for: profile, isSelected: false))
      } else if let cached = backgroundFleetSnapshots[profile.id] {
        otherSnapshots.append(cached)
      } else {
        otherSnapshots.append(FleetServerSnapshot.connecting(for: profile, isSelected: false))
      }
    }

    let telemetryList = fleetTelemetryList
    let aggregate = FleetAggregateSummary.aggregate(from: telemetryList)
    let needsActiveSummaries = serverFilterID == nil || serverFilterID == selectedProfileID
    let activeSummaries = needsActiveSummaries ? cachedActiveFleetSummaries : []
    let activeTorrents =
      (needsActiveSummaries && cachedActiveFleetSummaries == nil) ? torrents : nil

    return FleetSearchInput(
      revision: fleetSearchRevision,
      summariesGeneration: activeFleetSummariesGeneration,
      localeIdentifier: L10n.currentLocale,
      activeProfileID: selectedProfileID,
      activeProfileIndex: activeProfileIndex,
      activeTelemetry: activeTelemetry,
      activeTorrents: activeTorrents,
      activeSummaries: activeSummaries,
      otherSnapshots: otherSnapshots,
      telemetryList: telemetryList,
      aggregate: aggregate,
      profileCount: profiles.count
    )
  }

  nonisolated static func buildFleetSnapshots(
    from input: FleetSearchInput
  ) -> (snapshots: [FleetServerSnapshot], builtActiveSummaries: [FleetTorrentSummary]?)? {
    guard !Task.isCancelled else { return nil }
    let activeSummaries: [FleetTorrentSummary]
    var builtActiveSummaries: [FleetTorrentSummary]?

    if let prebuilt = input.activeSummaries {
      activeSummaries = prebuilt
    } else if let torrents = input.activeTorrents {
      var built: [FleetTorrentSummary] = []
      built.reserveCapacity(torrents.count)
      for (index, torrent) in torrents.enumerated() {
        if index & 511 == 0 && Task.isCancelled {
          return nil
        }
        built.append(FleetTorrentSummary(torrent: torrent))
      }
      activeSummaries = built
      builtActiveSummaries = built
    } else {
      activeSummaries = []
    }

    guard !Task.isCancelled else { return nil }
    var snapshots = input.otherSnapshots
    if let activeIndex = input.activeProfileIndex {
      let telemetry = input.activeTelemetry
      let activeSnapshot = FleetServerSnapshot(
        id: telemetry.id,
        profileName: telemetry.profileName,
        displayAddress: telemetry.displayAddress,
        engine: telemetry.engine,
        isSelected: telemetry.isSelected,
        isMonitoringEnabled: telemetry.isMonitoringEnabled,
        health: telemetry.health,
        isConnected: telemetry.isConnected,
        downloadSpeed: telemetry.downloadSpeed,
        uploadSpeed: telemetry.uploadSpeed,
        activeTorrentCount: telemetry.activeTorrentCount,
        totalTorrentCount: telemetry.totalTorrentCount,
        errorTorrentCount: telemetry.errorTorrentCount,
        isPTSafe: telemetry.isPTSafe,
        unsafeProtocols: telemetry.unsafeProtocols,
        lastErrorMessage: telemetry.lastErrorMessage,
        lastUpdatedAt: telemetry.lastUpdatedAt,
        torrentSummaries: activeSummaries
      )
      let insertAt = min(activeIndex, snapshots.count)
      snapshots.insert(activeSnapshot, at: insertAt)
    }

    return (snapshots, builtActiveSummaries)
  }

  func cacheActiveFleetSummariesIfCurrent(
    _ summaries: [FleetTorrentSummary],
    revision: UInt64,
    summariesGeneration: UInt64,
    profileID: UUID
  ) {
    guard cachedActiveFleetSummaries == nil,
      fleetSearchRevision == revision,
      activeFleetSummariesGeneration == summariesGeneration,
      selectedProfileID == profileID
    else {
      return
    }
    cachedActiveFleetSummaries = summaries
  }

  func searchFleet(
    query: String,
    serverFilterID: UUID? = nil,
    errorsOnly: Bool = false,
    limit: Int = 100
  ) -> [FleetSearchMatch] {
    FleetSearchEngine.search(
      query: query,
      in: fleetSnapshots,
      serverFilterID: serverFilterID,
      errorsOnly: errorsOnly,
      limit: limit,
      locale: Locale(identifier: L10n.currentLocale)
    )
  }

  func setFleetMonitoringEnabled(_ enabled: Bool, for profileID: UUID) {
    guard var profile = profiles.first(where: { $0.id == profileID }) else { return }
    guard profile.fleetMonitoringEnabled != enabled else { return }
    profile.fleetMonitoringEnabled = enabled
    _ = updateProfile(profile)
  }

  func refreshFleetNow() async {
    guard !isRefreshingFleet else { return }
    isRefreshingFleet = true
    defer { isRefreshingFleet = false }

    await refresh(forceSessionFetch: true, forceFullSync: true, isManual: true)
    guard !Task.isCancelled else { return }
    await fleetControlTask?.value
    guard !Task.isCancelled else { return }
    let updated = await fleetMonitor.pollAllMonitoredUpdatesOnce(
      profiles: profiles,
      selectedProfileID: selectedProfileID,
      forceSessionFetch: true
    )
    guard !Task.isCancelled else { return }
    for update in updated.values {
      applyBackgroundFleetSnapshotUpdate(update)
    }
  }

  func enforceFleetPTSafeMode(for profileID: UUID) async {
    if profileID == selectedProfileID {
      await enforcePTSafeModeNow()
      return
    }
    guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
    let targetToken = profile.fleetConnectionToken
    let priorSequence = lastAppliedFleetSequenceByProfileID[profileID]
    do {
      let updatedConfig = try await fleetMonitor.enforcePTSafeMode(for: profile)
      let cached = await fleetMonitor.cachedSnapshotUpdates()
      guard !Task.isCancelled,
        let currentProfile = profiles.first(where: { $0.id == profileID }),
        currentProfile.fleetConnectionToken == targetToken
      else {
        return
      }
      if let update = cached[profileID] {
        applyBackgroundFleetSnapshotUpdate(update)
        // A newer poll can supersede verification while its response is in flight.
        guard let displayed = backgroundFleetSnapshots[profileID],
          displayed.isPTSafe == updatedConfig.isPTSafe,
          displayed.unsafeProtocols == updatedConfig.unsafeProtocols
        else { return }
      } else if lastAppliedFleetSequenceByProfileID[profileID] != priorSequence {
        return
      } else if let existing = backgroundFleetSnapshots[profileID] {
        let updatedHealth = FleetServerSnapshot.deriveHealth(
          isMonitoringEnabled: existing.isMonitoringEnabled,
          isConnected: existing.isConnected,
          isPTSafe: updatedConfig.isPTSafe,
          errorTorrentCount: existing.errorTorrentCount,
          lastErrorMessage: existing.lastErrorMessage
        )
        let updatedSnapshot = FleetServerSnapshot(
          id: existing.id,
          profileName: existing.profileName,
          displayAddress: existing.displayAddress,
          engine: currentProfile.engine,
          isSelected: existing.isSelected,
          isMonitoringEnabled: existing.isMonitoringEnabled,
          health: updatedHealth,
          isConnected: existing.isConnected,
          downloadSpeed: existing.downloadSpeed,
          uploadSpeed: existing.uploadSpeed,
          activeTorrentCount: existing.activeTorrentCount,
          totalTorrentCount: existing.totalTorrentCount,
          errorTorrentCount: existing.errorTorrentCount,
          isPTSafe: updatedConfig.isPTSafe,
          unsafeProtocols: updatedConfig.unsafeProtocols,
          lastErrorMessage: existing.lastErrorMessage,
          lastUpdatedAt: Date(),
          torrentSummaries: existing.torrentSummaries
        )
        if profileID != selectedProfileID && currentProfile.fleetMonitoringEnabled {
          backgroundFleetSnapshots[profileID] = updatedSnapshot
        }
      }
      if updatedConfig.isPTSafe {
        showNotice(
          L10n.format("PT Safe Mode locked on %@.", currentProfile.name),
          style: .success
        )
      } else {
        showNotice(
          L10n.format(
            "Warning: %@ still reports %@ enabled.",
            currentProfile.name,
            updatedConfig.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    } catch {
      if Self.isCancellationOrProfileChange(error) {
        return
      }
      guard !Task.isCancelled,
        let currentProfile = profiles.first(where: { $0.id == profileID }),
        currentProfile.fleetConnectionToken == targetToken
      else {
        return
      }
      let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      showNotice(
        L10n.format("Failed to lock PT Safe Mode on %@: %@", currentProfile.name, redacted),
        style: .error
      )
    }
  }

  func openFleetOverview() {
    pendingJumpTarget = nil
    isFleetOverviewActive = true
  }

  func openServerErrors(for profileID: UUID) {
    pendingJumpTarget = nil
    isFleetOverviewActive = false
    if profileID != selectedProfileID {
      selectProfile(profileID)
    }
    sidebarFilter = .status(.errors)
  }

  func jumpToFleetTorrent(
    profileID: UUID,
    torrentID: TorrentID,
    openInspector: Bool = false
  ) {
    isQuickSwitcherPresented = false
    isFleetOverviewActive = false

    if profileID == selectedProfileID {
      pendingJumpTarget = nil
      selectAndScrollToFleetTorrent(torrentID: torrentID, openInspector: openInspector)
      return
    }

    guard profiles.contains(where: { $0.id == profileID }) else { return }
    selectProfile(profileID)
    pendingJumpTarget = PendingFleetJumpTarget(
      profileID: profileID,
      torrentID: torrentID,
      openInspector: openInspector
    )
  }

  func consumePendingJumpTargetIfReady() {
    guard let target = pendingJumpTarget else { return }
    guard target.profileID == selectedProfileID, hasCompletedFullTorrentSync else { return }
    pendingJumpTarget = nil
    selectAndScrollToFleetTorrent(
      torrentID: target.torrentID,
      openInspector: target.openInspector
    )
  }

  private func selectAndScrollToFleetTorrent(
    torrentID: TorrentID,
    openInspector: Bool
  ) {
    guard torrents.contains(where: { $0.id == torrentID }) else {
      showNotice(
        L10n.string("That torrent is no longer on this server."),
        style: .info
      )
      return
    }
    if !filteredTorrents.contains(where: { $0.id == torrentID }) {
      sidebarFilter = .status(.all)
      if !searchQuery.isEmpty {
        searchQuery = ""
      }
    }
    selectedTorrentIDs = [torrentID]
    selectionAnchorID = torrentID
    selectionFocusID = torrentID
    setKeyboardScrollTarget(torrentID)
    if openInspector {
      isInspectorPresented = true
    }
  }

  private func enqueueFleetControl(
    _ operation: @escaping @Sendable (FleetMonitor) async -> Void
  ) {
    let previous = fleetControlTask
    let monitor = fleetMonitor
    fleetControlTask = Task {
      await previous?.value
      await operation(monitor)
    }
  }

  private func reconcileFleetMonitor() {
    guard backgroundAutomationEnabled else { return }
    let profilesSnapshot = profiles
    let activeID = selectedProfileID
    let shouldRun = isPollingDesired
    let interval = fleetPollingInterval
    let shouldConfigureCallback = !hasConfiguredFleetMonitorCallback
    if shouldConfigureCallback {
      hasConfiguredFleetMonitorCallback = true
    }
    enqueueFleetControl { [weak self] monitor in
      if shouldConfigureCallback {
        await monitor.setOnSnapshotUpdate { [weak self] update in
          Task { @MainActor [weak self] in
            self?.applyBackgroundFleetSnapshotUpdate(update)
          }
        }
      }
      await monitor.updatePollingInterval(interval)
      await monitor.reconcile(
        profiles: profilesSnapshot,
        selectedProfileID: activeID,
        isRunning: shouldRun
      )
    }
  }

  func setFleetPausedInBackgroundForTesting(_ paused: Bool) async {
    await fleetControlTask?.value
    await fleetMonitor.setPausedInBackground(paused)
  }

  func cachedFleetSnapshotsForTesting() async -> [UUID: FleetServerSnapshot] {
    await fleetControlTask?.value
    return await fleetMonitor.cachedSnapshots()
  }

  private func applyBackgroundFleetSnapshotUpdate(_ update: FleetSnapshotUpdate) {
    let profileID = update.snapshot.id
    guard profileID != selectedProfileID,
      let profile = profiles.first(where: { $0.id == profileID }),
      profile.fleetMonitoringEnabled
    else {
      backgroundFleetSnapshots.removeValue(forKey: profileID)
      return
    }
    guard update.connectionToken == profile.fleetConnectionToken else {
      return
    }
    let lastApplied = lastAppliedFleetSequenceByProfileID[profileID] ?? 0
    guard update.sequence > lastApplied else {
      return
    }
    lastAppliedFleetSequenceByProfileID[profileID] = update.sequence
    backgroundFleetSnapshots[profileID] = update.snapshot
  }
}
