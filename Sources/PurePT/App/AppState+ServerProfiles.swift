import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - Server Profile Management

  func resetActiveServerState(clearTorrentsAndUI: Bool) -> Int {
    let nextEpoch = rpcExecutor.advanceConnectionEpoch()
    activeQBitSyncCount = 0
    sessionConfigGeneration += 1
    refreshGeneration += 1
    pollingTask?.cancel()
    pollingTask = nil
    profileSwitchTask?.cancel()
    profileSwitchTask = nil
    profileMetadataSyncTask?.cancel()
    profileMetadataSyncTask = nil
    clearInFlightActionsAndOverlays()
    pollTickCount = 0
    hasCompletedFullTorrentSync = false
    deltaTicksSinceFullSync = 0
    pendingForceFullSync = true
    pendingForceSessionFetch = true
    lastSuccessfulSyncAt = nil
    lastSyncedSessionState = nil
    hitAndRunForecastFilterBucket = nil
    hitAndRunForecastFilterIDs = nil
    isHitAndRunForecastPresented = false
    askPurePTFilterState = nil
    isAskPurePTSheetPresented = false
    pendingAskPurePTNavigation = nil
    askPurePT.handleActiveServerChanged()
    pollingBackoff.reset()
    currentBackoffDelay = nil
    notificationsPush.resetForServerSwitch()
    removalReclaimer.resetForServerSwitch(clearTorrentsAndUI: clearTorrentsAndUI)
    lastTransferHistoryRecordedAt = nil
    lastTransferHistoryHourStart = nil
    lastTransferHistoryTotalUploaded = nil
    lastTransferHistoryTotalDownloaded = nil
    cachedSeedingAggregation = nil
    cachedSeedingAnalytics = nil
    transferHistoryStore.flushAsync()
    transferHistory = transferHistoryStore.history(for: selectedProfileID)
    resetPortReachability()
    updateDiagnostics.resetForServerSwitch()
    watchFolder.resetForServerSwitch()
    rssWatcher.resetForServerSwitch()

    if clearTorrentsAndUI {
      cachedDirectorySuggestions = nil
      torrents = []
      sessionStats = nil
      sessionConfig = nil
      cancelInFlightInspectorDetailsRefresh()
      clearInspectorDetailCaches()
      frozenTorrentOrderKeys = nil
      isTorrentContextMenuOpen = false
      contextMenuHighlightedTorrentID = nil
      lastInspectedTorrentID = nil
      lastInspectedTorrentIdentityKey = nil
      sidebarFilter = .status(.all)
      selectedTorrentIDs = []
      selectionAnchorID = nil
      selectionFocusID = nil
      setKeyboardScrollTarget(nil)
      isLabelEditorPresented = false
      labelEditorTargetIDs = []
      serverCategories = []
      categoryGroups = []
      cachedCategoryGroupsState = nil
      isCategoryManagerPresented = false
      categoryManagerEditingName = nil
      categoryErrorMessage = nil
      isMoveDataSheetPresented = false
      moveDataTargetIDs = []
      trackerEditorRequest = nil
      isBatchTrackerReplaceSheetPresented = false
      batchTrackerReplaceTargetIDs = []
      switch pendingMainWindowSheet {
      case .labelEditor, .moveData, .trackerEditor, .batchTrackerReplace, .removal,
        .pauseConfirmation:
        pendingMainWindowSheet = nil
      default:
        break
      }
    }

    isUpdatingGlobalBandwidth = false
    isUpdatingDaemonSettings = false
    if !selectedProfile.isLocalTransmission {
      localDaemonStatus = .unknown
      isStartingLocalDaemon = false
    }
    fleetBridge.resetForServerSwitch()
    resetThroughputHistories()
    connectionState = .connecting
    syncFleetTelemetryCaches()
    syncDockTile()
    cancelPendingWidgetSnapshotWrites()
    publishWidgetSnapshotIfNeeded(forceImmediate: true)
    return nextEpoch
  }

  func scheduleProfileSynchronization(
    profile: ServerProfile,
    epoch: Int,
    checkLocalDaemon: Bool
  ) {
    if restoreSafetyHold.isProfileHeld(profile.id) {
      connectionState = .disconnected(
        L10n.string("Paused after restore. Review connection settings before reconnecting.")
      )
      return
    }
    profileSwitchTask = Task { [weak self] in
      guard let self else { return }
      guard await self.syncClientProfileIfNeeded(for: epoch) else { return }
      guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
      if self.isPollingDesired {
        self.profileSwitchTask = nil
        self.startPolling(initialManualRefresh: false)
      } else if self.lastRefreshStartedEpoch != epoch {
        await self.refresh(forceSessionFetch: true, forceFullSync: true)
      }
      if self.supportsCategories, !Task.isCancelled, epoch == self.connectionEpoch {
        await self.refreshCategories()
      }
      if checkLocalDaemon && profile.isLocalTransmission {
        guard !Task.isCancelled, epoch == self.connectionEpoch else { return }
        await self.checkLocalDaemonStatus()
      }
    }
  }

  func selectSidebarFilter(_ filter: SidebarFilter) {
    cancelPendingFleetBrowserRowOpen()
    isFleetOverviewActive = false
    clearHitAndRunForecastFilter()
    sidebarFilter = filter
  }

  func selectProfile(_ id: UUID) {
    cancelPendingFleetBrowserRowOpen()
    guard let profile = profilesByID[id] ?? profiles.first(where: { $0.id == id }) else { return }
    if id == selectedProfileID {
      isFleetOverviewActive = false
      pendingJumpTarget = nil
      return
    }
    let previousSelectedID = selectedProfileID
    selectedProfileID = id
    isFleetOverviewActive = false
    pendingJumpTarget = nil
    invalidateBackgroundFleetState(for: previousSelectedID)
    invalidateBackgroundFleetState(for: id)
    let epoch = resetActiveServerState(clearTorrentsAndUI: true)
    scheduleProfileSynchronization(profile: profile, epoch: epoch, checkLocalDaemon: true)
    reconcileFleetMonitor()
  }

  func hasPendingCredentialSave(for profileID: UUID) -> Bool {
    pendingCredentialSaveIDs.contains(profileID)
  }

  func hasFailedCredentialLoad(for profileID: UUID) -> Bool {
    serverCredentialFailures[profileID] != nil
  }

  /// Performs one user-initiated Keychain read for `profileID` and resumes polling on success.
  @discardableResult
  func retryServerCredentialAccess(for profileID: UUID) -> Bool {
    guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return false }
    do {
      let storedPassword = try credentialStore.loadPassword(for: profileID) ?? ""
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      serverCredentialFailures.removeValue(forKey: profileID)
      pendingCredentialSaveIDs.remove(profileID)
      pendingCredentialMigrationIDs.remove(profileID)
      pendingServerPasswordReplacementIDs.remove(profileID)
      profiles[index].password = storedPassword
      let updated = profiles[index]
      if profileID == selectedProfileID {
        let epoch = resetActiveServerState(clearTorrentsAndUI: true)
        scheduleProfileSynchronization(
          profile: updated,
          epoch: epoch,
          checkLocalDaemon: updated.isLocalTransmission
        )
      }
      reconcileFleetMonitor()
      return true
    } catch {
      let failure =
        KeychainAccessFailure.classify(error)
        ?? KeychainAccessFailure(
          kind: .other,
          status: nil,
          redactedMessage: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        )
      serverCredentialFailures[profileID] = failure
      if profileID == selectedProfileID {
        connectionState = .disconnected(failure.redactedMessage)
      }
      showNotice(failure.redactedMessage, style: .error)
      return false
    }
  }

  /// Explicitly replaces a server's stored Keychain password (allowing ACL reset on denial).
  @discardableResult
  func replaceServerPassword(
    _ newPassword: String,
    for profileID: UUID
  ) -> CredentialSaveStatus {
    guard !newPassword.isEmpty else {
      return .failed(L10n.string("Enter a replacement password."))
    }
    guard let index = profiles.firstIndex(where: { $0.id == profileID }) else {
      return .failed(L10n.string("Server profile not found."))
    }
    var updated = profiles[index]
    updated.password = newPassword
    return updateProfile(updated, explicitlyReplacePassword: true)
  }

  /// Performs one user-initiated retry pass across all currently recorded Keychain failures.
  func retryAllKeychainCredentialAccess() {
    for profileID in Array(serverCredentialFailures.keys) {
      _ = retryServerCredentialAccess(for: profileID)
    }
    for feedID in Array(rssCredentialFailures.keys) {
      _ = retryRSSFeedCredentialAccess(for: feedID)
    }
    for channelID in Array(pushCredentialFailures.keys) {
      _ = retryPushChannelCredentialAccess(for: channelID)
    }
  }

  @discardableResult
  func retryPendingCredentialSaves() -> Bool {
    retryPendingCredentialSavesInternal()
    return pendingCredentialSaveIDs.isEmpty
  }

  @discardableResult
  func updateProfile(
    _ updated: ServerProfile,
    clearStoredPasswordIfEmpty: Bool = false,
    explicitlyReplacePassword: Bool = false,
    confirmRestoredPasswordReentry: Bool = false
  ) -> CredentialSaveStatus {
    let previousProfile = profiles.first(where: { $0.id == updated.id })
    let endpointOrAccountChanged = Self.endpointOrAccountChanged(
      from: previousProfile,
      to: updated
    )
    let endpointOrCredentialsChanged = Self.connectionOrCredentialsChanged(
      from: previousProfile,
      to: updated
    )
    let isExplicitPasswordReplacement =
      !updated.password.isEmpty
      && (explicitlyReplacePassword
        || confirmRestoredPasswordReentry
        || previousProfile?.password != updated.password
        || pendingServerPasswordReplacementIDs.contains(updated.id))
    // Never publish a changed endpoint or account before its credential update or clear succeeds,
    // otherwise relaunch pairs the existing Keychain secret with the new server or user.
    let discardOnFailure =
      explicitlyReplacePassword
      || endpointOrAccountChanged
      || (endpointOrCredentialsChanged && hasFailedCredentialLoad(for: updated.id))
    let status = syncCredentialStore(
      for: updated,
      clearStoredPasswordIfEmpty: clearStoredPasswordIfEmpty,
      allowACLReset: explicitlyReplacePassword,
      retryOnFailure: !discardOnFailure
    )
    if status.isFailure && discardOnFailure {
      return status
    }
    if status == .saved, isExplicitPasswordReplacement {
      pendingServerPasswordReplacementIDs.remove(updated.id)
      clearRestoredServerPasswordReentry(for: updated.id)
    } else if status.isFailure, isExplicitPasswordReplacement {
      pendingServerPasswordReplacementIDs.insert(updated.id)
    } else if updated.password.isEmpty {
      pendingServerPasswordReplacementIDs.remove(updated.id)
    }
    var profileToPersist = updated
    if endpointOrAccountChanged {
      profileToPersist.activeEndpointID = nil
      profileToPersist.alternativeEndpoints = profileToPersist.alternativeEndpoints.map {
        $0.requiringReview()
      }
      serverIdentitiesByProfileID.removeValue(forKey: profileToPersist.id)
      endpointRecordsByProfileID.removeValue(forKey: profileToPersist.id)
      pendingEndpointConfirmations.removeValue(forKey: profileToPersist.id)
    } else if let activeID = profileToPersist.activeEndpointID,
      activeID != profileToPersist.primaryEndpoint.id
    {
      let candidate = profileToPersist.alternativeEndpoints.first { $0.id == activeID }
      let authorized = candidate.flatMap {
        EndpointFailoverCoordinator.authorizedEndpoint(
          matching: $0,
          in: profileToPersist,
          currentEndpoint: profileToPersist.primaryEndpoint
        )
      }
      if authorized == nil {
        profileToPersist.activeEndpointID = nil
      }
    }
    let previousEffectiveProfile = previousProfile.map { effectiveConnectionProfile(for: $0) }
    let nextEffectiveProfile = effectiveConnectionProfile(for: profileToPersist)
    let activeConnectionChanged = Self.connectionOrCredentialsChanged(
      from: previousEffectiveProfile,
      to: nextEffectiveProfile
    )
    do {
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      if let index = profiles.firstIndex(where: { $0.id == profileToPersist.id }) {
        profiles[index] = profileToPersist
      } else {
        profiles.append(profileToPersist)
      }
    }

    if profileToPersist.id == selectedProfileID {
      if endpointOrCredentialsChanged || activeConnectionChanged {
        let epoch = resetActiveServerState(clearTorrentsAndUI: true)
        scheduleProfileSynchronization(
          profile: profileToPersist,
          epoch: epoch,
          checkLocalDaemon: profileToPersist.isLocalTransmission
        )
      } else {
        if previousProfile?.name != profileToPersist.name {
          publishWidgetSnapshotIfNeeded(forceImmediate: true)
        }
        let epoch = connectionEpoch
        let targetForClient = effectiveConnectionProfile(for: profileToPersist)
        profileMetadataSyncTask?.cancel()
        profileMetadataSyncTask = Task { [weak self] in
          guard let self else { return }
          guard !Task.isCancelled,
            epoch == self.connectionEpoch,
            self.selectedProfileID == profileToPersist.id
          else {
            return
          }
          await self.client.updateProfile(targetForClient)
        }
      }
    }
    if endpointOrCredentialsChanged || activeConnectionChanged {
      cancelPendingFleetBrowserRowOpen()
    }
    if !profileToPersist.fleetMonitoringEnabled || profileToPersist.id == selectedProfileID
      || endpointOrCredentialsChanged || activeConnectionChanged
    {
      if profileToPersist.id != selectedProfileID
        && (endpointOrCredentialsChanged || activeConnectionChanged)
      {
        invalidateBackgroundFleetState(for: profileToPersist.id)
      } else {
        backgroundFleetSnapshots.removeValue(forKey: profileToPersist.id)
      }
      if profileToPersist.id != selectedProfileID && !profileToPersist.fleetMonitoringEnabled {
        pendingEndpointConfirmations.removeValue(forKey: profileToPersist.id)
        fleetBridge.dismissedEndpointConfirmationIDsByProfileID.removeValue(
          forKey: profileToPersist.id
        )
      }
    }
    reconcileFleetMonitor()
    return status
  }

  @discardableResult
  func clearStoredPassword(for profileID: UUID) -> CredentialSaveStatus {
    let status: CredentialSaveStatus
    do {
      try credentialStore.deletePassword(for: profileID)
      pendingCredentialMigrationIDs.remove(profileID)
      pendingCredentialSaveIDs.remove(profileID)
      pendingServerPasswordReplacementIDs.remove(profileID)
      serverCredentialFailures.removeValue(forKey: profileID)
      status = .saved
    } catch {
      pendingCredentialSaveIDs.insert(profileID)
      pendingServerPasswordReplacementIDs.remove(profileID)
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to delete RPC credential from Keychain: \(errorDesc, privacy: .public)"
      )
      showNotice(
        L10n.format(
          "Could not clear RPC password from Keychain: %@",
          errorDesc
        ),
        style: .error
      )
      status = .failed(errorDesc)
    }

    if let index = profiles.firstIndex(where: { $0.id == profileID }) {
      let hadPassword = !profiles[index].password.isEmpty
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      profiles[index].password = ""
      let updated = profiles[index]
      if profileID == selectedProfileID, hadPassword {
        let epoch = resetActiveServerState(clearTorrentsAndUI: true)
        if isPollingDesired {
          scheduleProfileSynchronization(profile: updated, epoch: epoch, checkLocalDaemon: false)
        } else {
          profileSwitchTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled,
              epoch == self.connectionEpoch,
              self.selectedProfileID == profileID
            else {
              return
            }
            _ = await self.syncClientProfileIfNeeded(for: epoch)
          }
        }
      } else if profileID != selectedProfileID && hadPassword {
        backgroundFleetSnapshots.removeValue(forKey: profileID)
      }
      reconcileFleetMonitor()
    }

    return status
  }

  @discardableResult
  func addProfile(_ profile: ServerProfile, selectImmediately: Bool = false) -> CredentialSaveStatus
  {
    let status = syncCredentialStore(for: profile, clearStoredPasswordIfEmpty: false)
    do {
      suppressPendingCredentialRetryInPersist = true
      defer { suppressPendingCredentialRetryInPersist = false }
      profiles.append(profile)
    }
    if selectImmediately {
      selectProfile(profile.id)
    } else {
      reconcileFleetMonitor()
    }
    return status
  }

  func deleteProfile(_ id: UUID) {
    guard profiles.count > 1 else { return }
    cancelPendingFleetBrowserRowOpen()
    deleteCredentialFromStore(for: id)
    transferHistoryStore.removeHistory(for: id)
    backgroundFleetSnapshots.removeValue(forKey: id)
    lastAppliedFleetSequenceByProfileID.removeValue(forKey: id)
    serverIdentitiesByProfileID.removeValue(forKey: id)
    endpointRecordsByProfileID.removeValue(forKey: id)
    pendingEndpointConfirmations.removeValue(forKey: id)
    if pendingJumpTarget?.profileID == id {
      pendingJumpTarget = nil
    }
    if pendingAskPurePTNavigation?.serverID == id {
      pendingAskPurePTNavigation = nil
    }
    profiles.removeAll { $0.id == id }
    askPurePT.handleProfileDeleted(id)
    if profiles.count <= 1 {
      isFleetOverviewActive = false
    }
    if selectedProfileID == id, let first = profiles.first {
      selectProfile(first.id)
    } else {
      reconcileFleetMonitor()
    }
  }

  func addDownloadDirPreset(_ path: String) {
    guard let normalized = DownloadDirectoryCatalog.normalizePath(path),
      let index = profiles.firstIndex(where: { $0.id == selectedProfileID })
    else { return }
    let alreadyExists = profiles[index].downloadDirPresets.contains {
      DownloadDirectoryCatalog.normalizePath($0) == normalized
    }
    if !alreadyExists {
      profiles[index].downloadDirPresets.append(normalized)
    }
  }

  func testConnection(for profile: ServerProfile) async -> Result<
    SessionConfig, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      let config = try await testClient.getSession()
      return .success(config)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  // MARK: - Onboarding & Launch at Login

  static func shouldPresentOnboardingOnLaunch(userDefaults: UserDefaults) -> Bool {
    if userDefaults.object(forKey: Keys.hasCompletedOnboarding) != nil {
      return !userDefaults.bool(forKey: Keys.hasCompletedOnboarding)
    }
    if userDefaults.data(forKey: Keys.profiles) != nil {
      return false
    }
    return true
  }

  func openOnboardingWizard() {
    refreshLaunchAtLoginStatus()
    if !isMainWindowOpen {
      pendingMainWindowSheet = .onboarding
      requestMainWindowFocus()
      return
    }
    guard !isAnyModalSheetPresented || isOnboardingPresented else { return }
    isOnboardingPresented = true
    requestMainWindowFocus()
  }

  func dismissOnboarding() {
    hasCompletedOnboarding = true
    isOnboardingPresented = false
    if pollingTask == nil && !isPollingDesired {
      startPolling()
    }
  }

  @discardableResult
  func applyOnboardingServerProfile(
    _ profile: ServerProfile,
    isRemote: Bool,
    confirmRestoredPasswordReentry: Bool = false
  ) -> CredentialSaveStatus {
    let targetIndex: Int? =
      if selectedProfile.isLocal == !isRemote,
        let selectedIndex = profiles.firstIndex(where: { $0.id == selectedProfileID })
      {
        selectedIndex
      } else if !isRemote {
        profiles.firstIndex(where: { $0.isLocal })
      } else {
        profiles.firstIndex(where: {
          !$0.isLocal && ($0.id == profile.id || $0.matchesEndpoint(of: profile))
        })
      }

    if let targetIndex {
      let existing = profiles[targetIndex]
      var updated = profile
      updated.id = existing.id
      if !existing.downloadDirPresets.isEmpty {
        updated.downloadDirPresets = existing.downloadDirPresets
      }
      if updated.remotePathMappings.isEmpty && !existing.remotePathMappings.isEmpty {
        updated.remotePathMappings = existing.remotePathMappings
      }
      if !isRemote {
        updated.name = existing.name
      }
      // Onboarding has no Keep Password confirmation. A later retry uses this
      // UUID, so never move an unreadable password to an unconfirmed connection.
      if updated.password.isEmpty, hasFailedCredentialLoad(for: existing.id),
        !existing.matchesConnection(of: updated)
      {
        return .notApplied(
          L10n.string(
            "Could not read RPC password from Keychain. Re-enter password or check Keychain access."
          ))
      }
      let status = updateProfile(
        updated,
        confirmRestoredPasswordReentry: confirmRestoredPasswordReentry && !updated.password.isEmpty
      )
      if let message = status.errorMessage, profiles[targetIndex] != updated {
        return .notApplied(message)
      }
      if updated.id != selectedProfileID {
        selectProfile(updated.id)
      }
      return status
    }

    return addProfile(profile, selectImmediately: true)
  }

  func enforcePTSafeMode(for profile: ServerProfile) async -> Result<
    SessionConfig, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      try await testClient.enforcePTSafeMode()
      let config = try await testClient.getSession()
      return .success(config)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  func fetchFreeSpace(for profile: ServerProfile, path: String) async -> Result<
    FreeSpaceResult, TransmissionRPCError
  > {
    let testClient = makeBackend(for: profile)
    do {
      let result = try await testClient.getFreeSpace(path: path)
      return .success(result)
    } catch let error as TransmissionRPCError {
      return .failure(error)
    } catch {
      return .failure(
        .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
      )
    }
  }

  func hasPendingServerCredentialReentry(for profileID: UUID) -> Bool {
    restoreSafetyHold.credentialsRequiringReentry.contains {
      $0.kind == .serverPassword && $0.targetID == profileID
    }
  }

  func clearRestoredServerPasswordReentry(for profileID: UUID) {
    guard !restoreSafetyHold.holdAllAfterCorruptState else { return }
    let beforeCount = restoreSafetyHold.credentialsRequiringReentry.count
    restoreSafetyHold.credentialsRequiringReentry.removeAll {
      $0.kind == .serverPassword && $0.targetID == profileID
    }
    if restoreSafetyHold.credentialsRequiringReentry.count != beforeCount {
      restoreSafetyHold.save(to: userDefaults)
    }
  }

  @discardableResult
  func applyOnboardingStep2(
    ptSafeMode: Bool,
    downloadDir: String?,
    launchAtLogin: Bool
  ) async -> Bool {
    let epoch = connectionEpoch

    func showPausedAfterRestoreNotice() {
      let message = L10n.string(
        "Paused after restore. Review connection settings before reconnecting."
      )
      connectionState = .disconnected(message)
      showNotice(message, style: .warning)
    }

    guard !restoreSafetyHold.holdAllAfterCorruptState else {
      showNotice(
        L10n.string(
          "Post-restore safety hold data was unreadable; "
            + "holding connections and automation until reviewed."
        ),
        style: .warning
      )
      return false
    }
    if restoreSafetyHold.heldProfileIDs.contains(selectedProfileID),
      hasPendingServerCredentialReentry(for: selectedProfileID)
    {
      showPausedAfterRestoreNotice()
      return false
    }
    ptSafeModeEnabled = ptSafeMode

    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedDir.isEmpty {
      addDownloadDirPreset(trimmedDir)
    }

    if launchAtLoginStatus != .unavailable, launchAtLogin != isLaunchAtLoginEnabled {
      setLaunchAtLogin(launchAtLogin)
    }

    _ = await syncClientProfileIfNeeded(for: epoch)
    guard epoch == connectionEpoch else { return false }

    func releaseHoldForApprovedOnboardingProfile() async -> Bool {
      guard !restoreSafetyHold.holdAllAfterCorruptState else { return false }
      let approvedID = selectedProfileID
      guard restoreSafetyHold.heldProfileIDs.contains(approvedID) else { return true }
      guard !hasPendingServerCredentialReentry(for: approvedID) else {
        showPausedAfterRestoreNotice()
        return false
      }
      // Lift in memory only so syncClientProfileIfNeeded can bind before persisting.
      restoreSafetyHold.heldProfileIDs.remove(approvedID)
      let synced = await syncClientProfileIfNeeded(for: epoch)
      guard synced,
        epoch == connectionEpoch,
        selectedProfileID == approvedID,
        !restoreSafetyHold.holdAllAfterCorruptState
      else {
        if epoch == connectionEpoch, selectedProfileID == approvedID {
          restoreSafetyHold.heldProfileIDs.insert(approvedID)
        }
        return false
      }
      restoreSafetyHold.save(to: userDefaults)
      reconcileFleetMonitor()
      return true
    }

    let testResult = await testConnection(for: selectedProfile)
    guard epoch == connectionEpoch else { return false }
    switch testResult {
    case .success(var currentConfig):
      guard await releaseHoldForApprovedOnboardingProfile(), epoch == connectionEpoch else {
        return false
      }
      sessionConfigGeneration += 1
      let mutationGen = sessionConfigGeneration
      var ptSafeEnforcementFailed = false
      if ptSafeMode && !currentConfig.isPTSafe {
        do {
          try await withBoundClient(for: epoch) { client in
            try await client.enforcePTSafeMode()
          }
        } catch {
          guard epoch == connectionEpoch else { return false }
          if Self.isCancellationOrProfileChange(error) {
            return false
          }
          ptSafeEnforcementFailed = true
          recordRPCError(error)
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          showNotice(
            L10n.format("Failed to enforce PT Safe Mode: %@", redacted),
            style: .error
          )
        }
        guard epoch == connectionEpoch else { return false }
      }
      if !trimmedDir.isEmpty && trimmedDir != currentConfig.downloadDir {
        do {
          try await withBoundClient(for: epoch) { client in
            try await client.setSession(SessionUpdate(downloadDir: trimmedDir))
          }
        } catch {
          guard epoch == connectionEpoch else { return false }
          if Self.isCancellationOrProfileChange(error) {
            return false
          }
          recordRPCError(error)
          let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          showNotice(
            L10n.format("Could not update default save folder: %@", redacted),
            style: .error
          )
        }
        guard epoch == connectionEpoch else { return false }
      }
      do {
        currentConfig = try await withBoundClient(for: epoch) { client in
          try await client.getSession()
        }
      } catch {
        if Self.isCancellationOrProfileChange(error) {
          return false
        }
        let redacted = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        Self.logger.warning(
          "Could not refresh session after onboarding: \(redacted, privacy: .public)"
        )
      }
      guard epoch == connectionEpoch else { return false }
      if mutationGen == sessionConfigGeneration {
        sessionConfig = currentConfig
      }
      if ptSafeMode && !currentConfig.isPTSafe && !ptSafeEnforcementFailed {
        showNotice(
          L10n.format(
            "Daemon still reports %@ enabled",
            currentConfig.unsafeProtocols.joined(separator: ", ")
          ),
          style: .warning
        )
      }
    case .failure(let error):
      if Self.isCancellationOrProfileChange(error) {
        return false
      }
      if restoreSafetyHold.isProfileHeld(selectedProfileID) {
        showPausedAfterRestoreNotice()
        return false
      }
      recordRPCError(error)
      let rawDetail = error.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.warning(
        "Onboarding connection check failed: \(redacted, privacy: .public)"
      )
      if ptSafeMode {
        showNotice(
          L10n.format(
            "Could not reach daemon (%@). PT Safe Mode will be enforced on first connect.",
            redacted
          ),
          style: .warning
        )
      } else {
        showNotice(
          L10n.format(
            "Could not reach daemon (%@). Settings saved locally.",
            redacted
          ),
          style: .warning
        )
      }
    }

    guard epoch == connectionEpoch else { return false }
    hasCompletedOnboarding = true
    isOnboardingPresented = false
    if pollingTask == nil && !isPollingDesired {
      startPolling()
    } else {
      await refresh(forceSessionFetch: true, forceFullSync: true)
    }
    return true
  }

  func refreshLaunchAtLoginStatus() {
    launchAtLoginStatus = launchAtLoginService.status
  }

  @discardableResult
  func setLaunchAtLogin(_ enabled: Bool) -> Bool {
    do {
      let updatedStatus = try launchAtLoginService.setEnabled(enabled)
      launchAtLoginStatus = updatedStatus
      if updatedStatus == .requiresApproval {
        showNotice(
          L10n.string(
            "Approve PurePT in System Settings → Login Items to finish enabling Launch at Login."
          ),
          style: .info
        )
      }
      return true
    } catch {
      refreshLaunchAtLoginStatus()
      showNotice(
        L10n.format("Could not update Launch at Login: %@", error.localizedDescription),
        style: .error
      )
      return false
    }
  }

  func openSystemSettingsLoginItems() {
    launchAtLoginService.openSystemSettingsLoginItems()
  }

}
