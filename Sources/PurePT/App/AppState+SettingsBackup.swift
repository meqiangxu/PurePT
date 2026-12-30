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
    let payload: SettingsBackupPayload
    do {
      payload = try captureCurrentSettings().payload
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return .failure(.incompleteOrCorruptSource(detail))
    }

    let storage = backupStorage
    let result: Result<BackupMetadataRecord, SettingsBackupError> = await Task.detached(
      priority: .userInitiated
    ) {
      do {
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
          try? storage.recordVerificationResult(succeeded: true, archiveURL: archiveURL, at: now)
        }
        return .success(report)
      } catch let backupError as SettingsBackupError {
        if let activeURL,
          activeURL.standardizedFileURL == archiveURL.standardizedFileURL
        {
          try? storage.recordVerificationResult(succeeded: false, archiveURL: archiveURL, at: now)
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
    password: String,
    allowUnreadableTrackerProfilesRecovery: Bool = false
  ) async -> Result<SettingsRestorePreview, SettingsBackupError> {
    await waitForInitialRSSLoad()
    let liveSnapshot: LiveSettingsSnapshot
    do {
      liveSnapshot = try captureCurrentSettings(
        allowUnreadableTrackerProfiles: allowUnreadableTrackerProfilesRecovery
      ).snapshot
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return .failure(.incompleteOrCorruptSource(detail))
    }
    let now = nowProvider()
    return await Task.detached(priority: .userInitiated) {
      do {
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

  private func drainSettingsWrites() throws {
    try flushRSSFeeds()
    guard hasCompletedInitialRSSLoad, !hasPendingRSSSave, pendingRSSURLChanges.isEmpty else {
      throw SettingsBackupError.incompleteOrCorruptSource("Pending RSS changes.")
    }
  }

  // Capture one main-actor revision before detaching the archive work.
  private func captureCurrentSettings(
    allowUnreadableTrackerProfiles: Bool = false
  ) throws -> (
    snapshot: LiveSettingsSnapshot, payload: SettingsBackupPayload
  ) {
    try drainSettingsWrites()
    return try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore, rssFeedStore: rssFeedStore, userDefaults: userDefaults,
      pushSecretStore: pushSecretStore, appVersion: currentAppVersion, capturedAt: nowProvider(),
      allowUnreadableTrackerProfiles: allowUnreadableTrackerProfiles)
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
      try drainSettingsWrites()
      // A missing profile row does not prove its former Keychain item is gone.
      let local = preview.liveSnapshot
      let reservedProfiles = preview.payload.serverProfiles.filter { incoming in
        !local.serverProfiles.contains { $0.id == incoming.id }
          && ((try? profileStore.hasStoredCredential(for: incoming.id)) ?? true)
      }
      let reservedFeeds = preview.payload.rssFeeds.filter { incoming in
        guard !local.rssFeeds.contains(where: { $0.id == incoming.id }) else { return false }
        do { return try rssFeedStore.loadFeedURL(for: incoming.id) != nil } catch { return true }
      }
      plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview,
        conflictChoices: conflictChoices,
        acknowledgedWeakeningIDs: acknowledgedWeakeningIDs,
        reservedProfileIDs: Set(reservedProfiles.map(\.id)),
        reservedFeedIDs: Set(reservedFeeds.map(\.id)),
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
    isApplyingSettingsRestore = true
    defer { isApplyingSettingsRestore = false }
    let previousSelection = selectedProfileID
    if restoreSafetyHold.holdWatchFolder { stopWatchFolderMonitor() }
    if restoreSafetyHold.holdOutgoingNotifications
      || !restoreSafetyHold.heldPushChannelIDs.isEmpty
    {
      cancelActivePushDispatchTasks()
    }
    for id in restoreSafetyHold.heldRSSFeedIDs {
      rssFeedURLRevisions[id] = UUID()
      rssPreviewItemsByFeedID[id] = nil
    }

    if !plan.finalProfiles.isEmpty {
      let existingByID = Dictionary(
        profiles.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      profiles = plan.finalProfiles.map { incoming in
        var resolved = incoming
        if let existing = existingByID[incoming.id],
          existing.matchesEndpoint(of: incoming), existing.rpcURL == incoming.rpcURL,
          existing.username == incoming.username,
          !existing.password.isEmpty
        {
          resolved.password = existing.password
        }
        return resolved
      }
    }
    let survivingProfileIDs = Set(profiles.map(\.id))
    let reentryServerIDs = Set(
      restoreSafetyHold.credentialsRequiringReentry
        .filter { $0.kind == .serverPassword }
        .map(\.targetID)
    )
    let stalePendingIDs =
      restoreSafetyHold.heldProfileIDs
      .union(reentryServerIDs)
      .union(pendingServerPasswordReplacementIDs.subtracting(survivingProfileIDs))
      .union(pendingCredentialSaveIDs.subtracting(survivingProfileIDs))
    pendingServerPasswordReplacementIDs.subtract(stalePendingIDs)
    pendingCredentialSaveIDs.subtract(stalePendingIDs)
    if let selectedID = plan.finalSelectedProfileID,
      profiles.contains(where: { $0.id == selectedID })
    {
      selectedProfileID = selectedID
    }
    var restoredSelectionEpoch: Int?
    if selectedProfileID != previousSelection || restoreSafetyHold.isProfileHeld(selectedProfileID)
    {
      restoredSelectionEpoch = resetActiveServerState(clearTorrentsAndUI: true)
    }
    reconcileFleetMonitor()
    ptSafeModeEnabled = plan.finalPTSafeModeEnabled
    confirmBeforeDelete = plan.finalConfirmBeforeDelete
    if let trackers = plan.finalTrackerProfiles {
      trackerProfiles = trackers
      trackerProfilesUnreadable = false
    }
    hitAndRunPolicy = plan.finalHitAndRunPolicy
    trackerQuotaAlertPolicy = plan.finalTrackerQuotaAlertPolicy
    reclaimCriteria = plan.finalReclaimCriteria
    watchFolderSettings = Self.loadWatchFolderSettings(from: userDefaults)
    notificationSettings = plan.finalNotifications
    pushNotificationSettings = plan.finalPushNotifications
    notificationsPush.reconcileChannels(
      keeping: Set(plan.finalPushNotifications.channels.map(\.id))
    )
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
    updateDiagnostics.autoCheckForUpdates = prefs.autoCheckForUpdates
    if !prefs.autoCheckForUpdates { stopBackgroundUpdateChecks() }
    if let freq = UpdateCheckFrequency(rawValue: prefs.updateCheckFrequency) {
      updateDiagnostics.updateCheckFrequency = freq
    }
    syncInAppUpdaterPreferences()

    if fromOnboarding {
      if plan.finalProfiles.isEmpty {
        // Keep setup pending so an empty archive cannot dismiss onboarding
        // into the synthetic fallback Local Mac daemon.
        hasCompletedOnboarding = false
        userDefaults.set(false, forKey: Keys.hasCompletedOnboarding)
      } else {
        completeOnboardingAfterRestore()
      }
    }

    if restoreSafetyHold.isProfileHeld(selectedProfileID) {
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
    } else if selectedProfileID != previousSelection,
      let restoredSelectionEpoch,
      isPollingDesired,
      !isOnboardingPresented
    {
      scheduleProfileSynchronization(
        profile: selectedProfile,
        epoch: restoredSelectionEpoch,
        checkLocalDaemon: true
      )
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
    if restoreSafetyHold.holdAllAfterCorruptState {
      guard hasCompletedInitialRSSLoad else { return }
      restoreSafetyHold.heldRSSFeedIDs.formUnion(rssFeeds.map(\.id))
      restoreSafetyHold.heldPushChannelIDs.formUnion(pushNotificationSettings.channels.map(\.id))
    }
    restoreSafetyHold.heldProfileIDs.removeAll()
    restoreSafetyHold.holdAllAfterCorruptState = false
    restoreSafetyHold.save(to: userDefaults)
    reconcileFleetMonitor()
    if backgroundAutomationEnabled && !isOnboardingPresented {
      startPolling(initialManualRefresh: true)
    }
  }

  var releasableRestoredRSSFeedIDs: Set<UUID> {
    guard !restoreSafetyHold.holdAllAfterCorruptState else { return [] }
    return restoreSafetyHold.heldRSSFeedIDs.subtracting(
      restoreSafetyHold.pendingRSSFeedURLReentryIDs
    )
  }

  func releaseRestoredRSSFeedHold(id: UUID) {
    guard !restoreSafetyHold.holdAllAfterCorruptState,
      !restoreSafetyHold.hasPendingRSSFeedURLReentry(id)
    else { return }
    guard restoreSafetyHold.heldRSSFeedIDs.remove(id) != nil else { return }
    restoreSafetyHold.save(to: userDefaults)
  }

  func releaseAllRestoredRSSFeedsHold() {
    guard !restoreSafetyHold.holdAllAfterCorruptState,
      !restoreSafetyHold.heldRSSFeedIDs.isEmpty
    else { return }
    let remaining = restoreSafetyHold.heldRSSFeedIDs.intersection(
      restoreSafetyHold.pendingRSSFeedURLReentryIDs
    )
    guard remaining != restoreSafetyHold.heldRSSFeedIDs else { return }
    restoreSafetyHold.heldRSSFeedIDs = remaining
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
