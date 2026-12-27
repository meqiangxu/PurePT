import Foundation
import Observation
import PurePTCore

/// Isolates update-checking and diagnostic sheet state from high-frequency torrent polling.
@Observable
@MainActor
final class UpdateDiagnosticsStore {
  var isUpdateSheetPresented: Bool = false
  var feedbackSheetKind: FeedbackReportKind?
  var lastRPCErrorCategory: DiagnosticErrorCategory = .none
  var updateCheckState: UpdateCheckState = .idle
  var autoCheckForUpdates: Bool
  var updateCheckFrequency: UpdateCheckFrequency
  var lastUpdateCheckAt: Date?
  var skippedUpdateVersion: String?
  var remindLaterUntil: Date?
  var isBackgroundCheckingForUpdates: Bool = false
  var isUsingInAppUpdater: Bool = false
  var canCheckForInAppUpdates: Bool = false

  @ObservationIgnored var backgroundUpdateCheckTask: Task<Void, Never>?
  @ObservationIgnored var hasAttemptedLaunchUpdateCheck: Bool = false
  @ObservationIgnored var activeUpdateCheckIsManual: Bool = false
  @ObservationIgnored var isUpdateCheckInFlight: Bool = false
  @ObservationIgnored var updateCheckWaiters: [CheckedContinuation<Void, Never>] = []

  var canCheckForUpdates: Bool {
    if isUsingInAppUpdater {
      return canCheckForInAppUpdates
    }
    return updateCheckState != .checking
  }

  init(
    autoCheckForUpdates: Bool = true,
    updateCheckFrequency: UpdateCheckFrequency = .daily,
    lastUpdateCheckAt: Date? = nil,
    skippedUpdateVersion: String? = nil,
    remindLaterUntil: Date? = nil
  ) {
    self.autoCheckForUpdates = autoCheckForUpdates
    self.updateCheckFrequency = updateCheckFrequency
    self.lastUpdateCheckAt = lastUpdateCheckAt
    self.skippedUpdateVersion = skippedUpdateVersion
    self.remindLaterUntil = remindLaterUntil
  }

  /// Resets server-scoped diagnostic state when switching active server profiles.
  func resetForServerSwitch() {
    lastRPCErrorCategory = .none
  }
}
