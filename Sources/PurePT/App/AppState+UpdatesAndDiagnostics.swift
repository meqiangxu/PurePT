import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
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

  func syncInAppUpdaterPreferences() {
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

  func reconcileBackgroundUpdateScheduler() {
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

  func resetThroughputHistories() {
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

  func recordRPCError(_ error: Error) {
    lastRPCErrorCategory = DiagnosticErrorCategory.classify(error)
  }

}
