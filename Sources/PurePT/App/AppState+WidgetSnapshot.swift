import Foundation
import OSLog
import PurePTCore

extension AppState {
  nonisolated static let widgetSnapshotLogger = Logger(
    subsystem: "com.purept.app",
    category: "WidgetSnapshot"
  )
  static let widgetSnapshotDiskWriteInterval: TimeInterval = 5.0
  static let widgetCenterReloadInterval: TimeInterval = 60.0
  static let widgetSnapshotHeartbeatInterval: TimeInterval = 60.0
  static let widgetSnapshotFailureRetryInterval: TimeInterval = 15.0

  func shouldVerifyWidgetSession(at now: Date) -> Bool {
    guard widgetSnapshotStore != nil else { return false }
    guard let lastCheck = lastWidgetSessionCheckAt else { return true }
    let age = now.timeIntervalSince(lastCheck)
    return age < 0 || age >= Self.widgetSnapshotHeartbeatInterval
      || shouldPublishWidgetHeartbeat(at: now)
  }

  func shouldPublishWidgetHeartbeat(at now: Date) -> Bool {
    guard widgetSnapshotStore != nil else { return false }
    if let lastFailure = lastWidgetSnapshotFailureAt {
      return abs(now.timeIntervalSince(lastFailure)) >= Self.widgetSnapshotFailureRetryInterval
    }
    guard let lastPublished = lastWidgetSnapshotPublishedAt else { return true }
    return abs(now.timeIntervalSince(lastPublished)) >= Self.widgetSnapshotHeartbeatInterval
  }

  struct WidgetSnapshotSignature: Equatable {
    let serverID: UUID
    let serverName: String
    let isConnected: Bool
    let isPTSafe: Bool?
    let isTurtleModeEnabled: Bool?
    let errorCount: Int
    let protectedCount: Int
  }

  struct PendingWidgetSnapshotJob: Sendable {
    let profile: ServerProfile
    let sessionStats: SessionStats?
    let sessionConfig: SessionConfig?
    let torrents: [Torrent]
    let hitAndRunPolicy: HitAndRunPolicy
    let trackerProfiles: [TrackerProfile]
    let precomputedHitAndRunEvaluations: [TorrentID: HitAndRunEvaluation]
    let isConnected: Bool
    let connectionError: String?
    let now: Date
    let snapshotDate: Date
    var shouldReloadWidget: Bool
  }

  func flushWidgetSnapshotWritesForTesting() async {
    while let task = widgetSnapshotWriteTask ?? priorWidgetSnapshotWriteTask {
      if widgetSnapshotWriteTask == nil {
        priorWidgetSnapshotWriteTask = nil
      }
      await task.value
    }
  }

  private func isWidgetSnapshotWriteDue(at now: Date) -> Bool {
    // Keep the heartbeat tied to the poll, but space disk writes from actual completion.
    guard !widgetSnapshotSaveInFlight else { return false }
    if let saved = lastWidgetSnapshotSavedAt,
      abs(now.timeIntervalSince(saved)) < Self.widgetSnapshotDiskWriteInterval
    {
      return false
    }
    guard let lastPublished = lastWidgetSnapshotPublishedAt else { return true }
    return abs(now.timeIntervalSince(lastPublished)) >= Self.widgetSnapshotDiskWriteInterval
  }

  private func isWidgetCenterReloadDue(at now: Date) -> Bool {
    guard !widgetCenterReloadInFlight else { return false }
    guard let lastReload = lastWidgetCenterReloadAt else { return true }
    return abs(now.timeIntervalSince(lastReload)) >= Self.widgetCenterReloadInterval
  }

  func shouldFlushPendingWidgetSnapshot(at now: Date) -> Bool {
    guard widgetSnapshotStore != nil else { return false }
    if lastWidgetSnapshotFailureAt != nil {
      return false
    }
    if hasPendingWidgetSnapshotWrite && isWidgetSnapshotWriteDue(at: now) {
      return true
    }
    // An active worker will reload after a successful save. Queuing an unchanged copy
    // here would also bypass retry backoff if the in-flight save fails.
    return widgetSnapshotWriteTask == nil && hasPendingWidgetCenterReload
      && lastWidgetSnapshotSignature != nil
      && isWidgetCenterReloadDue(at: now)
  }

  func cancelPendingWidgetSnapshotWrites() {
    pendingWidgetSnapshotJob = nil
    hasPendingWidgetSnapshotWrite = false
    widgetSnapshotSaveInFlight = false
    hasPendingWidgetCenterReload = false
    pendingWidgetReloadOnly = false
    widgetCenterReloadInFlight = false
    widgetSnapshotWriteTaskToken = nil
    if let currentTask = widgetSnapshotWriteTask {
      priorWidgetSnapshotWriteTask = currentTask
      currentTask.cancel()
      widgetSnapshotWriteTask = nil
    }
  }

  func publishWidgetSnapshotIfNeeded(
    forceImmediate: Bool,
    connectionError: String? = nil,
    markDirtyIfThrottled: Bool = true
  ) {
    guard let store = widgetSnapshotStore else { return }
    let now = nowProvider()
    let signature = WidgetSnapshotSignature(
      serverID: selectedProfile.id,
      serverName: selectedProfile.name,
      isConnected: connectionState.isConnected,
      isPTSafe: sessionConfig?.isPTSafe,
      isTurtleModeEnabled: sessionConfig?.altSpeedEnabled,
      errorCount: errorCount,
      protectedCount: protectedTorrentCount
    )
    let signatureChanged = signature != lastWidgetSnapshotSignature
    // Back off only a retry of the same status. A new safety state must publish immediately.
    if !forceImmediate,
      signature == lastFailedWidgetSnapshotSignature,
      let lastFailure = lastWidgetSnapshotFailureAt,
      abs(now.timeIntervalSince(lastFailure)) < Self.widgetSnapshotFailureRetryInterval
    {
      return
    }
    let isStructuralChange = forceImmediate || signatureChanged
    // Replacing a queued snapshot keeps its reload and adds no disk write.
    if !isStructuralChange, pendingWidgetSnapshotJob == nil, !isWidgetSnapshotWriteDue(at: now) {
      if markDirtyIfThrottled {
        hasPendingWidgetSnapshotWrite = true
      }
      schedulePendingWidgetCenterReloadIfDue(at: now, store: store)
      return
    }

    let computedReload = isStructuralChange || isWidgetCenterReloadDue(at: now)
    let inheritedReload =
      (pendingWidgetSnapshotJob?.shouldReloadWidget ?? false) || pendingWidgetReloadOnly
    let shouldReloadWidget = computedReload || inheritedReload
    pendingWidgetReloadOnly = false
    hasPendingWidgetSnapshotWrite = false
    hasPendingWidgetCenterReload = !shouldReloadWidget

    lastWidgetSnapshotFailureAt = nil
    lastFailedWidgetSnapshotSignature = nil
    lastWidgetSnapshotSignature = signature
    lastWidgetSnapshotPublishedAt = now

    // Neither a settings-only shortcut nor a speed-only poll refreshes the entire snapshot.
    let snapshotDate =
      signature.isConnected
      ? min(lastSuccessfulSyncAt ?? .distantPast, lastWidgetSessionCheckAt ?? .distantPast)
      : now
    let job = PendingWidgetSnapshotJob(
      profile: selectedProfile,
      sessionStats: sessionStats,
      sessionConfig: sessionConfig,
      torrents: torrents,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerProfiles: trackerProfiles,
      precomputedHitAndRunEvaluations: hitAndRunEvaluationsByID,
      isConnected: connectionState.isConnected,
      connectionError: connectionError,
      now: now,
      snapshotDate: snapshotDate,
      shouldReloadWidget: shouldReloadWidget
    )
    // Coalesce superseded snapshots to latest-only while preserving any pending widget reload.
    pendingWidgetSnapshotJob = job
    startWidgetSnapshotWorkerIfNeeded(store: store)
  }

  private func schedulePendingWidgetCenterReloadIfDue(at now: Date, store: WidgetSnapshotStore) {
    guard widgetSnapshotWriteTask == nil, hasPendingWidgetCenterReload,
      lastWidgetSnapshotFailureAt == nil,
      lastWidgetSnapshotSignature != nil,
      isWidgetCenterReloadDue(at: now)
    else {
      return
    }
    hasPendingWidgetCenterReload = false
    pendingWidgetReloadOnly = true
    startWidgetSnapshotWorkerIfNeeded(store: store)
  }

  private func startWidgetSnapshotWorkerIfNeeded(store: WidgetSnapshotStore) {
    guard widgetSnapshotWriteTask == nil else { return }
    let reloader = widgetCenterReloader
    let saveOverride = widgetSnapshotSaveOverrideForTesting
    let priorTask = priorWidgetSnapshotWriteTask
    priorWidgetSnapshotWriteTask = nil
    let taskToken = UUID()
    widgetSnapshotWriteTaskToken = taskToken
    widgetSnapshotWriteTask = Task { @MainActor [weak self] in
      defer {
        if let self, self.widgetSnapshotWriteTaskToken == taskToken {
          self.widgetSnapshotWriteTask = nil
          self.widgetSnapshotWriteTaskToken = nil
        }
      }
      if let priorTask {
        await priorTask.value
      }
      while let self, !Task.isCancelled, self.widgetSnapshotWriteTaskToken == taskToken {
        if let nextJob = self.pendingWidgetSnapshotJob {
          self.pendingWidgetSnapshotJob = nil
          self.widgetSnapshotSaveInFlight = true
          self.widgetCenterReloadInFlight = nextJob.shouldReloadWidget
          let detached = Task.detached(priority: .utility) { () -> Bool in
            guard !Task.isCancelled else { return true }
            let snapshot = WidgetStatusSnapshot.build(
              profile: nextJob.profile,
              sessionStats: nextJob.sessionStats,
              sessionConfig: nextJob.sessionConfig,
              torrents: nextJob.torrents,
              hitAndRunPolicy: nextJob.hitAndRunPolicy,
              precomputedHitAndRunEvaluations: nextJob.precomputedHitAndRunEvaluations,
              trackerProfiles: nextJob.trackerProfiles,
              isConnected: nextJob.isConnected,
              connectionError: nextJob.connectionError,
              now: nextJob.snapshotDate
            )
            guard !Task.isCancelled else { return true }
            do {
              if let saveOverride {
                try await saveOverride(snapshot)
              } else {
                try store.save(snapshot)
              }
              if !Task.isCancelled, nextJob.shouldReloadWidget {
                reloader.reloadStatusWidget()
              }
              return true
            } catch {
              let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
              Self.widgetSnapshotLogger.error(
                "Failed to persist widget snapshot: \(redacted, privacy: .public)"
              )
              return false
            }
          }
          let succeeded = await withTaskCancellationHandler {
            await detached.value
          } onCancel: {
            detached.cancel()
          }
          guard !Task.isCancelled, self.widgetSnapshotWriteTaskToken == taskToken else { return }
          self.widgetSnapshotSaveInFlight = false
          self.widgetCenterReloadInFlight = false
          if !succeeded {
            self.handleWidgetSnapshotFailure(for: nextJob)
          } else {
            let completedAt = self.nowProvider()
            self.lastWidgetSnapshotSavedAt = completedAt
            if nextJob.shouldReloadWidget {
              self.lastWidgetCenterReloadAt = completedAt
            }
          }
        } else {
          guard
            self.pendingWidgetReloadOnly
              || (self.hasPendingWidgetCenterReload && self.lastWidgetSnapshotFailureAt == nil
                && self.lastWidgetSnapshotSignature != nil
                && self.isWidgetCenterReloadDue(at: self.nowProvider()))
          else { break }
          self.pendingWidgetReloadOnly = false
          self.hasPendingWidgetCenterReload = false
          self.widgetCenterReloadInFlight = true
          await Self.reloadWidgetOffMain(reloader: reloader)
          guard !Task.isCancelled, self.widgetSnapshotWriteTaskToken == taskToken else { return }
          self.widgetCenterReloadInFlight = false
          self.lastWidgetCenterReloadAt = self.nowProvider()
        }
      }
    }
  }

  private static func reloadWidgetOffMain(reloader: any WidgetCenterReloading) async {
    let detached = Task.detached(priority: .utility) {
      guard !Task.isCancelled else { return }
      reloader.reloadStatusWidget()
    }
    await withTaskCancellationHandler {
      await detached.value
    } onCancel: {
      detached.cancel()
    }
  }

  func handleWidgetSnapshotFailure(for job: PendingWidgetSnapshotJob) {
    if pendingWidgetSnapshotJob != nil {
      // The newer write must deliver any reload that the failed save could not request.
      if job.shouldReloadWidget {
        pendingWidgetSnapshotJob?.shouldReloadWidget = true
        hasPendingWidgetCenterReload = false
      }
      return
    }
    hasPendingWidgetCenterReload = false
    pendingWidgetReloadOnly = false
    lastFailedWidgetSnapshotSignature = lastWidgetSnapshotSignature
    lastWidgetSnapshotSignature = nil
    lastWidgetSnapshotFailureAt = job.now
  }
}
