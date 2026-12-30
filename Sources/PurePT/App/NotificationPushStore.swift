import Foundation
import Observation
import PurePTCore

/// Isolates notification, push delivery, and quota alert state from live speed polling.
@Observable
@MainActor
final class NotificationPushStore {
  var notificationAuthorizationState: NotificationAuthorizationState = .notDetermined
  var pushTestResultsByChannelID: [UUID: PushDeliveryResult] = [:]
  var pushTestingChannelIDs: Set<UUID> = []
  var lastPushDeliveryError: String?
  var activeQuotaAlerts: [TrackerQuotaAlert] = []
  var pushCredentialFailures: [UUID: KeychainAccessFailure] = [:]

  @ObservationIgnored var credentialRevisions: [UUID: UUID] = [:]
  @ObservationIgnored var notificationTracker = NotificationEventTracker()
  @ObservationIgnored var pushEventTracker = PushNotificationEventTracker()
  @ObservationIgnored var lastDiskSpaceAlertCheckAt: Date?
  @ObservationIgnored var diskSpaceCheckTask: Task<Void, Never>?
  @ObservationIgnored var diskSpaceCheckToken: UUID?
  @ObservationIgnored var activePushDispatchTasks: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored var lastQuotaAlertsRecomputedAt: Date?
  @ObservationIgnored var quotaAlertsNeedsRecompute: Bool = true
  @ObservationIgnored var quotaAlertsDeferredByCooldown: Bool = false

  /// Cancels active push dispatch tasks and clears the task dictionary.
  func cancelActivePushDispatchTasks() {
    let tasks = activePushDispatchTasks.values
    activePushDispatchTasks.removeAll()
    for task in tasks {
      task.cancel()
    }
  }

  /// Removes per-channel failure, test-result, testing, and revision state for removed channels.
  func reconcileChannels(keeping validIDs: Set<UUID>) {
    if pushCredentialFailures.keys.contains(where: { !validIDs.contains($0) }) {
      pushCredentialFailures = pushCredentialFailures.filter { validIDs.contains($0.key) }
    }
    if pushTestResultsByChannelID.keys.contains(where: { !validIDs.contains($0) }) {
      pushTestResultsByChannelID = pushTestResultsByChannelID.filter { validIDs.contains($0.key) }
    }
    if credentialRevisions.keys.contains(where: { !validIDs.contains($0) }) {
      credentialRevisions = credentialRevisions.filter { validIDs.contains($0.key) }
    }
    if pushTestingChannelIDs.contains(where: { !validIDs.contains($0) }) {
      pushTestingChannelIDs.formIntersection(validIDs)
    }
  }

  /// Resets server-scoped notification, push, disk-space, and quota-alert state on switch.
  func resetForServerSwitch() {
    notificationTracker.reset()
    pushEventTracker.resetActiveServerBaseline()
    lastDiskSpaceAlertCheckAt = nil
    diskSpaceCheckTask?.cancel()
    diskSpaceCheckTask = nil
    diskSpaceCheckToken = nil
    cancelActivePushDispatchTasks()
    activeQuotaAlerts = []
    quotaAlertsNeedsRecompute = true
    quotaAlertsDeferredByCooldown = false
    lastQuotaAlertsRecomputedAt = nil
  }
}
