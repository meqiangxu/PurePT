import Foundation
import Observation
import PurePTCore

/// Isolates removal confirmation and disk-reclaimer state from high-frequency torrent polling.
@Observable
@MainActor
final class RemovalReclaimerStore {
  var isDiskReclaimerPresented: Bool = false
  var pendingRemoval: PendingRemovalRequest?
  var pendingPauseConfirmation: PendingPauseConfirmation?
  var removalSafetyRevision: UInt64 = 0
  var payloadGroupingRevision: UInt64 = 0
  var reclaimInputsRevision: UInt64 = 0
  var cachedReclaimReportRevision: UInt64 = 0

  @ObservationIgnored var cachedRemovalSafetyFingerprint:
    (revision: UInt64, fingerprint: RemovalSafetyKey.PayloadFingerprint)?
  @ObservationIgnored var removalSafetyFingerprintRecomputeCountForTesting: Int = 0
  @ObservationIgnored var activePayloadGrouping: PayloadGroupingTask?
  @ObservationIgnored var cachedPayloadGroups: CachedPayloadGroups?
  @ObservationIgnored var cachedReclaimReport: CachedReclaimReport? {
    didSet {
      cachedReclaimReportRevision &+= 1
    }
  }
  @ObservationIgnored var activeReclaimBuild: ActiveReclaimReportBuild?
  @ObservationIgnored var trackerRefresh:
    (epoch: Int, ids: Set<TorrentID>, task: Task<Bool, Never>)?
  @ObservationIgnored var trackerSnapshot:
    (epoch: Int, hosts: [TorrentID: [String]], expires: Date)?
  @ObservationIgnored var nextReclaimBuildToken: UInt64 = 0
  @ObservationIgnored var payloadGroupingHookForTesting: (@Sendable () async -> Void)?
  @ObservationIgnored var reclaimReportRecomputeCountForTesting: Int = 0
  @ObservationIgnored var payloadGroupsRebuildCountForTesting: Int = 0
  @ObservationIgnored var reclaimReportStaleRejectCountForTesting: Int = 0
  @ObservationIgnored var reclaimReportCoalesceCountForTesting: Int = 0
  @ObservationIgnored var reclaimReportCancelCountForTesting: Int = 0
  @ObservationIgnored var reclaimReportBuildHookForTesting:
    (
      @Sendable (
        ReclaimReportRequestKey, [Torrent], HitAndRunPolicy, [TorrentID: HitAndRunEvaluation],
        [TorrentID: TorrentID]?
      ) async -> ReclaimReport
    )?

  /// Cancels any in-flight reclaim report build and records the cancellation count.
  func cancelActiveReclaimReportBuild() {
    guard let active = activeReclaimBuild else { return }
    activeReclaimBuild = nil
    active.task.cancel()
    reclaimReportCancelCountForTesting += 1
  }

  /// Resets server-scoped reclaim caches, background builds, and optionally pending modals.
  func resetForServerSwitch(clearTorrentsAndUI: Bool) {
    cancelActiveReclaimReportBuild()
    trackerRefresh?.task.cancel()
    trackerRefresh = nil
    trackerSnapshot = nil
    cachedReclaimReport = nil
    cachedPayloadGroups = nil
    activePayloadGrouping?.cancel()
    activePayloadGrouping = nil
    if clearTorrentsAndUI {
      pendingRemoval = nil
      pendingPauseConfirmation = nil
    }
  }
}
