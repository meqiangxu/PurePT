import Foundation
import Observation
import PurePTCore

/// Isolates fleet overview, quick-switcher, and background monitor state from core polling.
@Observable
@MainActor
final class FleetBridgeStore {
  var isFleetOverviewActive: Bool = false
  var isQuickSwitcherPresented: Bool = false
  var isRefreshingFleet: Bool = false
  var backgroundFleetSnapshots: [UUID: FleetServerSnapshot] = [:]
  var activeServerTelemetry: FleetServerTelemetry
  var fleetConnectionCounts: FleetConnectionCounts
  var fleetSearchRevision: UInt64 = 0
  // Quick Switcher ranks by activity. Keep rate-only updates off Fleet Overview's sync search.
  var fleetActivityRevision: UInt64 = 0
  var pendingJumpTarget: PendingFleetJumpTarget?

  @ObservationIgnored let fleetMonitor: FleetMonitor
  @ObservationIgnored var fleetControlTask: Task<Void, Never>?
  @ObservationIgnored var hasConfiguredFleetMonitorCallback: Bool = false
  @ObservationIgnored var cachedActiveFleetSummaries: [FleetTorrentSummary]?
  @ObservationIgnored var activeFleetSummariesGeneration: UInt64 = 0
  @ObservationIgnored var activeFleetSummaryBuildCountForTesting: Int = 0
  @ObservationIgnored var lastAppliedFleetSequenceByProfileID: [UUID: UInt64] = [:]
  @ObservationIgnored var lastSuccessfulRefreshAt: Date?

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

  /// Resets server-scoped jump targets and cached active-server fleet summaries on switch.
  func resetForServerSwitch() {
    pendingJumpTarget = nil
    invalidateActiveFleetSummaries()
    lastSuccessfulRefreshAt = nil
  }
}
