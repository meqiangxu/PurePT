import Foundation
import PurePTCore

extension AppState {
  static let widgetSnapshotDiskWriteInterval: TimeInterval = 5.0
  static let widgetCenterReloadInterval: TimeInterval = 60.0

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
    let precomputedHitAndRunEvaluations: [TorrentID: HitAndRunEvaluation]
    let isConnected: Bool
    let connectionError: String?
    let now: Date
    var shouldReloadWidget: Bool
  }

  func flushWidgetSnapshotWritesForTesting() async {
    while let task = widgetSnapshotWriteTask {
      await task.value
    }
  }

  func cancelPendingWidgetSnapshotWrites() {
    pendingWidgetSnapshotJob = nil
    widgetSnapshotWriteTaskToken = nil
    widgetSnapshotWriteTask?.cancel()
    widgetSnapshotWriteTask = nil
  }

  func publishWidgetSnapshotIfNeeded(
    forceImmediate: Bool,
    connectionError: String? = nil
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
    let isStructuralChange = forceImmediate || signatureChanged
    if !isStructuralChange,
      let lastPublished = lastWidgetSnapshotPublishedAt,
      abs(now.timeIntervalSince(lastPublished)) < Self.widgetSnapshotDiskWriteInterval
    {
      return
    }

    let shouldReloadWidget: Bool
    if isStructuralChange {
      shouldReloadWidget = true
    } else if let lastReload = lastWidgetCenterReloadAt {
      shouldReloadWidget =
        abs(now.timeIntervalSince(lastReload)) >= Self.widgetCenterReloadInterval
    } else {
      shouldReloadWidget = true
    }

    lastWidgetSnapshotSignature = signature
    lastWidgetSnapshotPublishedAt = now
    if shouldReloadWidget {
      lastWidgetCenterReloadAt = now
    }

    var job = PendingWidgetSnapshotJob(
      profile: selectedProfile,
      sessionStats: sessionStats,
      sessionConfig: sessionConfig,
      torrents: torrents,
      hitAndRunPolicy: hitAndRunPolicy,
      precomputedHitAndRunEvaluations: hitAndRunEvaluationsByID,
      isConnected: connectionState.isConnected,
      connectionError: connectionError,
      now: now,
      shouldReloadWidget: shouldReloadWidget
    )

    if let existing = pendingWidgetSnapshotJob {
      // Coalesce superseded snapshots to latest-only while preserving any pending widget reload.
      job.shouldReloadWidget = existing.shouldReloadWidget || job.shouldReloadWidget
    }
    pendingWidgetSnapshotJob = job

    guard widgetSnapshotWriteTask == nil else { return }
    let reloader = widgetCenterReloader
    let taskToken = UUID()
    widgetSnapshotWriteTaskToken = taskToken
    widgetSnapshotWriteTask = Task { @MainActor [weak self] in
      defer {
        if let self, self.widgetSnapshotWriteTaskToken == taskToken {
          self.widgetSnapshotWriteTask = nil
          self.widgetSnapshotWriteTaskToken = nil
        }
      }
      while let self,
        !Task.isCancelled,
        self.widgetSnapshotWriteTaskToken == taskToken,
        let nextJob = self.pendingWidgetSnapshotJob
      {
        self.pendingWidgetSnapshotJob = nil
        let detached = Task.detached(priority: .utility) {
          guard !Task.isCancelled else { return }
          let snapshot = WidgetStatusSnapshot.build(
            profile: nextJob.profile,
            sessionStats: nextJob.sessionStats,
            sessionConfig: nextJob.sessionConfig,
            torrents: nextJob.torrents,
            hitAndRunPolicy: nextJob.hitAndRunPolicy,
            precomputedHitAndRunEvaluations: nextJob.precomputedHitAndRunEvaluations,
            isConnected: nextJob.isConnected,
            connectionError: nextJob.connectionError,
            now: nextJob.now
          )
          guard !Task.isCancelled else { return }
          do {
            try store.save(snapshot)
            if !Task.isCancelled, nextJob.shouldReloadWidget {
              reloader.reloadStatusWidget()
            }
          } catch {
            // Best-effort snapshot publish; never interrupt interactive polling.
          }
        }
        await withTaskCancellationHandler {
          await detached.value
        } onCancel: {
          detached.cancel()
        }
      }
    }
  }
}
