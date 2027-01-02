import Foundation
import Observation
import PurePTCore
import os

/// Isolates fleet overview, quick-switcher, and background monitor state from core polling.
@Observable
@MainActor
final class FleetBridgeStore {
  var isFleetOverviewActive: Bool = false
  var fleetOverviewTab: FleetOverviewTab = .overview
  var isQuickSwitcherPresented: Bool = false
  var isRefreshingFleet: Bool = false
  var backgroundFleetSnapshots: [UUID: FleetServerSnapshot] = [:]
  var activeServerTelemetry: FleetServerTelemetry
  var fleetConnectionCounts: FleetConnectionCounts
  var fleetSearchRevision: UInt64 = 0
  // Quick Switcher ranks by activity. Keep rate-only updates off Fleet Overview's sync search.
  var fleetActivityRevision: UInt64 = 0
  var fleetBrowserRevision: UInt64 = 0
  var fleetBrowserRateRevision: UInt64 = 0
  var trackerProfilesRevision: UInt64 = 0
  var pendingJumpTarget: PendingFleetJumpTarget?
  var isFleetBatchSheetPresented: Bool = false
  var activeFleetBatchPreview: FleetBatchPreview?
  var activeFleetBatchResult: FleetBatchExecutionResult?
  var isFleetBatchRunning: Bool = false
  var isFleetBatchReconciling: Bool = false
  var fleetBatchRetryBlockedMessage: String?
  var isMultiServerImportSheetPresented: Bool = false
  var multiServerImportSource: MultiServerImportSource?
  var multiServerImportDrafts: [MultiServerImportTargetDraft] = []
  var multiServerImportPathInputDrafts: [UUID: String] = [:]
  var multiServerImportProbes: [UUID: MultiServerImportServerProbe] = [:]
  var multiServerImportPlan: MultiServerImportReviewPlan?
  var multiServerImportResult: MultiServerImportExecutionResult?
  var multiServerImportConfig: MultiServerImportConfig = MultiServerImportConfig()
  var isMultiServerImportProbing: Bool = false
  var isMultiServerImportExecuting: Bool = false
  var isTrackerFailureGroupsSheetPresented: Bool = false
  var activeTrackerFailureSnapshot: TrackerFailureIncidentSnapshot = .empty
  var activeTrackerCleanupPreview: TrackerCleanupRemovalPreview?
  var activeTrackerCleanupResult: TrackerCleanupRemovalResult?
  var activeTrackerCleanupArchiveValidation: TaskArchiveOfflineValidation?
  var activeTrackerCleanupArchiveWasCancelled: Bool = false
  var isTrackerCleanupRunning: Bool = false

  @ObservationIgnored let fleetMonitor: FleetMonitor
  @ObservationIgnored var trackerFailureTracker: TrackerFailureTracker = TrackerFailureTracker()
  @ObservationIgnored var trackerFailureEvidenceDirty: Bool = true
  @ObservationIgnored var lastTrackerFailureProfileID: UUID?
  @ObservationIgnored var lastTrackerFailureProfileName: String?
  @ObservationIgnored var lastTrackerFailureConnectionEpoch: Int?
  @ObservationIgnored var lastTrackerFailureLocale: String?
  @ObservationIgnored var lastSkippedTrackerFailureObservedAt: Date?
  @ObservationIgnored var trackerFailureRebuildCountForTesting: Int = 0
  @ObservationIgnored var fleetControlTask: Task<Void, Never>?
  @ObservationIgnored var fleetBatchExecutionTask: Task<FleetBatchExecutionResult, Never>?
  @ObservationIgnored var fleetBatchPrepareGeneration: UInt64 = 0
  @ObservationIgnored var fleetBatchReconcileGeneration: UInt64 = 0
  @ObservationIgnored var multiServerImportProbeGeneration: UInt64 = 0
  @ObservationIgnored var multiServerImportProbeMonitorGenerations: [UUID: UInt64] = [:]
  @ObservationIgnored var multiServerImportProbeTask: Task<Void, Never>?
  @ObservationIgnored var multiServerImportIsFullProbing: Bool = false
  @ObservationIgnored var multiServerImportDestinationProbeTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored var multiServerImportDestinationProbeGenerations: [UUID: UInt64] = [:]
  @ObservationIgnored var multiServerImportActiveDestinationProbeGenerations: [UUID: UInt64] = [:]
  @ObservationIgnored var multiServerImportPathDebounceNanoseconds: UInt64 = 300_000_000
  @ObservationIgnored var multiServerImportExecutionTask:
    Task<MultiServerImportExecutionResult, Never>?
  @ObservationIgnored var hasConfiguredFleetMonitorCallback: Bool = false
  @ObservationIgnored var cachedActiveFleetSummaries: [FleetTorrentSummary]?
  @ObservationIgnored var activeFleetSummariesGeneration: UInt64 = 0
  @ObservationIgnored var activeFleetSummaryBuildCountForTesting: Int = 0
  @ObservationIgnored var lastAppliedFleetSequenceByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored var lastAppliedFleetGenerationByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored var minAcceptedFleetGenerationByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored var pendingFleetResetProfileIDs: Set<UUID> = []
  @ObservationIgnored var fleetProfileGenerationByID: [UUID: UInt64] = [:]
  @ObservationIgnored var fleetProfileTokenByID: [UUID: String] = [:]
  @ObservationIgnored var fleetActiveBindingTokenByID: [UUID: String] = [:]
  var backgroundFleetActiveEndpoints: [UUID: ServerEndpoint] = [:]
  @ObservationIgnored var backgroundFleetMonitorGenerations: [UUID: UInt64] = [:]
  @ObservationIgnored var dismissedEndpointConfirmationIDsByProfileID: [UUID: UUID] = [:]
  @ObservationIgnored let fleetUpdateStamps = OSAllocatedUnfairLock<[UUID: UInt64]>(
    initialState: [:]
  )
  @ObservationIgnored
  var backgroundFleetSnapshotObserversForTesting:
    [UUID: @MainActor (UUID, FleetServerSnapshot) -> Void] = [:]
  @ObservationIgnored var fleetRowOpenGeneration: UInt64 = 0
  @ObservationIgnored var fleetRowOpenTask: Task<Void, Never>?
  @ObservationIgnored var fleetSessionRotationByID: [UUID: Int] = [:]
  @ObservationIgnored var lastSuccessfulRefreshAt: Date?
  @ObservationIgnored var pendingFleetRateChangedIDs: Set<TorrentID> = []
  @ObservationIgnored var pendingFleetRateRequiresFullPatch: Bool = false
  @ObservationIgnored var cachedActiveFleetDisambiguators: ActiveFleetDisambiguatorCache?
  @ObservationIgnored var activeFleetDisambiguatorRebuildCountForTesting: Int = 0
  @ObservationIgnored var activeFleetRatePatchRowCountForTesting: Int = 0

  /// Cached duplicate/collision row disambiguators for the active server's torrent list.
  struct ActiveFleetDisambiguatorCache {
    struct Entry {
      let index: Int
      let disambiguator: Int?
    }

    let profileID: UUID
    let connectionGeneration: UInt64
    let torrentCount: Int
    let hasDuplicates: Bool
    /// Populated only for `TorrentID` values with duplicate occurrences or colliding fallback IDs.
    let duplicateEntriesByTorrentID: [TorrentID: [Entry]]
  }

  init(
    fleetMonitor: FleetMonitor,
    activeServerTelemetry: FleetServerTelemetry,
    fleetConnectionCounts: FleetConnectionCounts
  ) {
    self.fleetMonitor = fleetMonitor
    self.activeServerTelemetry = activeServerTelemetry
    self.fleetConnectionCounts = fleetConnectionCounts
  }

  /// Invalidates cached active-server fleet summaries so the next search rebuilds them.
  func invalidateActiveFleetSummaries() {
    cachedActiveFleetSummaries = nil
    activeFleetSummariesGeneration &+= 1
  }

  /// Clears cached row disambiguators and pending sparse rate-patch IDs after structural changes.
  func invalidateActiveFleetDisambiguators() {
    cachedActiveFleetDisambiguators = nil
    pendingFleetRateChangedIDs.removeAll()
    pendingFleetRateRequiresFullPatch = false
  }

  /// Records torrent IDs with volatile changes so the next rate tick builds sparse patches only.
  func recordPendingFleetRateChanges(_ changedIDs: [TorrentID], totalTorrentCount: Int) {
    guard !pendingFleetRateRequiresFullPatch, !changedIDs.isEmpty else { return }
    let limit = max(128, totalTorrentCount / 2)
    for id in changedIDs {
      pendingFleetRateChangedIDs.insert(id)
      if pendingFleetRateChangedIDs.count > limit {
        pendingFleetRateChangedIDs.removeAll()
        pendingFleetRateRequiresFullPatch = true
        return
      }
    }
  }

  /// Resets server-scoped jump targets and cached active-server fleet summaries on switch.
  func resetForServerSwitch() {
    pendingJumpTarget = nil
    activeTrackerCleanupArchiveValidation = nil
    activeTrackerCleanupArchiveWasCancelled = false
    invalidateActiveFleetSummaries()
    invalidateActiveFleetDisambiguators()
    lastSuccessfulRefreshAt = nil
  }
}
