import Foundation
import OSLog
import PurePTCore

extension AppState {
  // MARK: - Offline Encrypted Settings Backup & Restore

  func createSettingsBackup(
    password: String,
    iterations: Int = EncryptedArchiveContainer.defaultPBKDF2Iterations
  ) async -> Result<BackupMetadataRecord, SettingsBackupError> {
    guard !password.isEmpty else {
      return .failure(.emptyPassword)
    }
    await waitForInitialRSSLoad()
    do {
      try flushRSSFeeds()
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return .failure(.incompleteOrCorruptSource(detail))
    }

    let profileStore = self.profileStore
    let rssStore = self.rssFeedStore
    let defaultsBox = profileStore.userDefaultsBox
    let pushSecrets = self.pushSecretStore
    let version = self.currentAppVersion
    let capturedAt = self.nowProvider()
    let storage = self.backupStorage

    let result: Result<BackupMetadataRecord, SettingsBackupError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
        let (_, payload) = try SettingsBackupCaptureService.captureLiveSnapshot(
          profileStore: profileStore,
          rssFeedStore: rssStore,
          userDefaults: defaultsBox.defaults,
          pushSecretStore: pushSecrets,
          appVersion: version,
          capturedAt: capturedAt
        )
        let record = try storage.writeAndVerifyGeneration(
          payload: payload,
          password: password,
          iterations: iterations,
          verifyRehearsal: true
        )
        return .success(record)
      } catch let backupError as SettingsBackupError {
        return .failure(backupError)
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        return .failure(.incompleteOrCorruptSource(detail))
      }
    }.value

    if case .success(let record) = result {
      self.lastBackupMetadata = record
    }
    return result
  }

  func inspectBackupCopyDestination(
    _ destinationURL: URL,
    overwrite: Bool = false
  ) -> Result<[BackupCopyDestinationWarning], SettingsBackupError> {
    do {
      return .success(
        try backupStorage.inspectCopyDestination(destinationURL, overwrite: overwrite)
      )
    } catch let backupError as SettingsBackupError {
      return .failure(backupError)
    } catch {
      return .failure(
        .storageFailed(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  func saveEncryptedBackupCopy(
    to destinationURL: URL,
    overwrite: Bool = false
  ) -> Result<BackupCopyResult, SettingsBackupError> {
    do {
      return .success(
        try backupStorage.saveEncryptedCopy(to: destinationURL, overwrite: overwrite)
      )
    } catch let backupError as SettingsBackupError {
      return .failure(backupError)
    } catch {
      return .failure(
        .storageFailed(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  func testSettingsBackup(
    at archiveURL: URL,
    password: String
  ) async -> Result<BackupVerificationReport, SettingsBackupError> {
    let storage = self.backupStorage
    let activeURL = storage.activeArchiveURL()
    let now = self.nowProvider()

    let result: Result<BackupVerificationReport, SettingsBackupError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
        let report = try SettingsBackupRestoreEngine.testArchive(
          at: archiveURL,
          password: password,
          now: now
        )
        if let activeURL,
          activeURL.standardizedFileURL == archiveURL.standardizedFileURL
        {
          try? storage.recordVerificationResult(succeeded: true, at: now)
        }
        return .success(report)
      } catch let backupError as SettingsBackupError {
        if let activeURL,
          activeURL.standardizedFileURL == archiveURL.standardizedFileURL
        {
          try? storage.recordVerificationResult(succeeded: false, at: now)
        }
        return .failure(backupError)
      } catch {
        return .failure(
          .corruptedArchive(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
        )
      }
    }.value

    if let refreshed = storage.loadMetadataIndex() {
      self.lastBackupMetadata = refreshed
    }
    return result
  }

  func previewSettingsRestore(
    at archiveURL: URL,
    password: String
  ) async -> Result<SettingsRestorePreview, SettingsBackupError> {
    await waitForInitialRSSLoad()
    try? flushRSSFeeds()

    let profileStore = self.profileStore
    let rssStore = self.rssFeedStore
    let defaultsBox = profileStore.userDefaultsBox
    let pushSecrets = self.pushSecretStore
    let version = self.currentAppVersion
    let now = self.nowProvider()

    return await Task.detached(priority: .userInitiated) {
      do {
        let (liveSnapshot, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
          profileStore: profileStore,
          rssFeedStore: rssStore,
          userDefaults: defaultsBox.defaults,
          pushSecretStore: pushSecrets,
          appVersion: version,
          capturedAt: now
        )
        let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
          archiveURL: archiveURL,
          password: password,
          liveSnapshot: liveSnapshot,
          now: now
        )
        return .success(preview)
      } catch let backupError as SettingsBackupError {
        return .failure(backupError)
      } catch {
        return .failure(
          .corruptedArchive(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
        )
      }
    }.value
  }

  func commitSettingsRestore(
    preview: SettingsRestorePreview,
    conflictChoices: [String: RestoreConflictChoice],
    acknowledgedWeakeningIDs: Set<String>,
    fromOnboarding: Bool = false,
    beforeUserDefaultsWriteHook: (@Sendable () throws -> Void)? = nil
  ) async -> Result<RestoreCommitResult, SettingsBackupError> {
    let now = self.nowProvider()
    let plan: SettingsRestorePlan
    do {
      plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview,
        conflictChoices: conflictChoices,
        acknowledgedWeakeningIDs: acknowledgedWeakeningIDs,
        now: now
      )
    } catch let backupError as SettingsBackupError {
      return .failure(backupError)
    } catch {
      return .failure(
        .validationFailed(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }

    let committer = SettingsRestoreCommitter()
    let commitResult: RestoreCommitResult
    do {
      commitResult = try committer.commit(
        plan: plan,
        profileStore: profileStore,
        rssFeedStore: rssFeedStore,
        userDefaults: userDefaults,
        pushSecretStore: pushSecretStore,
        rollbackDirectoryURL: backupStorage.rollbackDirectoryURL,
        beforeUserDefaultsWriteHook: beforeUserDefaultsWriteHook
      )
    } catch let backupError as SettingsBackupError {
      return .failure(backupError)
    } catch {
      return .failure(
        .storageFailed(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }

    // Apply safety hold first so property observers never trigger outbound actions.
    restoreSafetyHold = commitResult.safetyHoldState
    stopWatchFolderMonitor()
    pollingTask?.cancel()
    pollingTask = nil
    isPollingDesired = false
    rssPollingTask?.cancel()
    rssPollingTask = nil
    cancelActivePushDispatchTasks()

    if !plan.finalProfiles.isEmpty {
      let existingByID = Dictionary(
        profiles.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      profiles = plan.finalProfiles.map { incoming in
        var resolved = incoming
        if let existing = existingByID[incoming.id],
          existing.normalizedEndpointKey == incoming.normalizedEndpointKey,
          !existing.password.isEmpty
        {
          resolved.password = existing.password
        }
        return resolved
      }
    }
    if let selectedID = plan.finalSelectedProfileID,
      profiles.contains(where: { $0.id == selectedID })
    {
      selectedProfileID = selectedID
    }
    ptSafeModeEnabled = plan.finalPTSafeModeEnabled
    confirmBeforeDelete = plan.finalConfirmBeforeDelete
    hitAndRunPolicy = plan.finalHitAndRunPolicy
    trackerQuotaAlertPolicy = plan.finalTrackerQuotaAlertPolicy
    reclaimCriteria = plan.finalReclaimCriteria
    watchFolderSettings = Self.loadWatchFolderSettings(from: userDefaults)
    notificationSettings = plan.finalNotifications
    pushNotificationSettings = plan.finalPushNotifications
    rssFeeds = plan.finalRSSFeeds
    hasCompletedInitialRSSLoad = true
    hasPendingRSSSave = false
    lastRSSPersistErrorMessage = nil

    let prefs = plan.finalGeneralPreferences
    if let mode = AppLanguageMode(rawValue: prefs.languageMode) {
      languageMode = mode
    }
    if let mode = AppAppearanceMode(rawValue: prefs.appearanceMode) {
      appearanceMode = mode
    }
    pollingInterval = prefs.pollingInterval
    fleetPollingInterval = prefs.fleetPollingInterval
    pausePollingInBackground = prefs.pausePollingInBackground
    if let mode = MenuBarDisplayMode(rawValue: prefs.menuBarDisplayMode) {
      menuBarDisplayMode = mode
    }
    isSidebarSparklineExpanded = prefs.isSidebarSparklineExpanded
    isSidebarTrackersExpanded = prefs.isSidebarTrackersExpanded
    isSidebarLabelsExpanded = prefs.isSidebarLabelsExpanded
    if let mode = TorrentViewMode(rawValue: prefs.torrentViewMode) {
      torrentViewMode = mode
    }
    if let density = CardDensity(rawValue: prefs.cardDensity) {
      cardDensity = density
    }
    if let badge = DockBadgeMode(rawValue: prefs.dockBadgeMode) {
      dockBadgeMode = badge
    }
    autoCheckForUpdates = prefs.autoCheckForUpdates
    if let freq = UpdateCheckFrequency(rawValue: prefs.updateCheckFrequency) {
      updateCheckFrequency = freq
    }

    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
    }

    if fromOnboarding {
      completeOnboardingAfterRestore()
    }

    return .success(commitResult)
  }

  private func completeOnboardingAfterRestore() {
    hasCompletedOnboarding = true
    userDefaults.set(true, forKey: Keys.hasCompletedOnboarding)
    isOnboardingPresented = false
  }

  // MARK: - Post-Restore Safety Hold Release Controls

  func releaseRestoredConnectionsHold() {
    guard !restoreSafetyHold.heldProfileIDs.isEmpty || restoreSafetyHold.holdAllAfterCorruptState
    else { return }
    restoreSafetyHold.heldProfileIDs.removeAll()
    restoreSafetyHold.holdAllAfterCorruptState = false
    restoreSafetyHold.save(to: userDefaults)
    reconcileFleetMonitor()
    if backgroundAutomationEnabled && !isOnboardingPresented {
      startPolling(initialManualRefresh: true)
    }
  }

  func releaseRestoredRSSFeedHold(id: UUID) {
    guard restoreSafetyHold.heldRSSFeedIDs.remove(id) != nil else { return }
    restoreSafetyHold.save(to: userDefaults)
  }

  func releaseAllRestoredRSSFeedsHold() {
    guard !restoreSafetyHold.heldRSSFeedIDs.isEmpty else { return }
    restoreSafetyHold.heldRSSFeedIDs.removeAll()
    restoreSafetyHold.save(to: userDefaults)
  }

  func releaseRestoredWatchFolderHold() {
    guard restoreSafetyHold.holdWatchFolder else { return }
    restoreSafetyHold.holdWatchFolder = false
    restoreSafetyHold.save(to: userDefaults)
    reconcileWatchFolderMonitor(forceRestart: true)
  }

  func releaseRestoredNotificationsHold() {
    guard restoreSafetyHold.holdOutgoingNotifications else { return }
    restoreSafetyHold.holdOutgoingNotifications = false
    restoreSafetyHold.save(to: userDefaults)
  }

  func dismissRestoreSafetyHoldSummaryIfCleared() {
    guard !restoreSafetyHold.hasAnyActiveHold else { return }
    restoreSafetyHold = .inactive
    restoreSafetyHold.save(to: userDefaults)
  }

  func listExistingWatchedTorrentFiles() -> [URL] {
    guard let folderURL = watchFolderSettings.resolvedFolderURL else { return [] }
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: folderURL,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return []
    }
    return
      entries
      .filter { $0.pathExtension.lowercased() == "torrent" }
      .sorted {
        $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent)
          == .orderedAscending
      }
  }
}
