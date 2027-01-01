import AppKit
import Foundation
import OSLog
import PurePTCore
import SwiftUI

extension AppState {
  // MARK: - macOS Notifications

  func refreshNotificationAuthorizationState() async {
    notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
  }

  @discardableResult
  func requestNotificationAuthorization() async -> Bool {
    do {
      let granted = try await notificationDeliverer.requestAuthorization()
      notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
      return granted
    } catch {
      notificationAuthorizationState = await notificationDeliverer.authorizationStatus()
      showNotice(
        L10n.format("Could not request notification permission: %@", error.localizedDescription),
        style: .warning
      )
      return false
    }
  }

  func deliverNotifications(_ payloads: [AppNotificationPayload]) async {
    guard !restoreSafetyHold.holdOutgoingNotifications else { return }
    for payload in payloads {
      do {
        try await notificationDeliverer.deliver(payload)
      } catch {
        showNotice(
          L10n.format("Could not deliver macOS notification: %@", error.localizedDescription),
          style: .warning
        )
      }
    }
  }

  func cancelActivePushDispatchTasks() {
    for task in activePushDispatchTasks.values {
      task.cancel()
    }
    activePushDispatchTasks.removeAll()
  }

  func enqueuePushEvents(_ events: [PushNotificationEvent]) {
    guard !restoreSafetyHold.holdOutgoingNotifications else { return }
    guard !events.isEmpty, pushNotificationSettings.hasActiveDeliveryTarget else { return }
    var settingsSnapshot = pushNotificationSettings
    settingsSnapshot.channels = settingsSnapshot.channels.filter {
      !restoreSafetyHold.isPushChannelHeld($0.id) && pushCredentialFailures[$0.id] == nil
    }
    guard settingsSnapshot.hasActiveDeliveryTarget else { return }
    for channel in settingsSnapshot.channels
    where notificationsPush.credentialRevisions[channel.id] == nil {
      notificationsPush.credentialRevisions[channel.id] = UUID()
    }
    let revisions = notificationsPush.credentialRevisions
    let taskID = UUID()
    let task = Task { [weak self] in
      guard let self else { return }
      defer { self.activePushDispatchTasks.removeValue(forKey: taskID) }
      guard !Task.isCancelled else { return }
      let results = await self.pushDispatcher.dispatch(
        events, settings: settingsSnapshot, credentialRevisions: revisions
      ) { [weak self] id, failure in
        await self?.recordPushCredentialFailure(failure, for: id, revision: revisions[id])
      }
      guard !Task.isCancelled else { return }
      let current = results.filter {
        self.notificationsPush.credentialRevisions[$0.channelID] == revisions[$0.channelID]
      }
      if let firstFailure = current.first(where: { !$0.succeeded }) {
        self.lastPushDeliveryError = firstFailure.message
      } else if current.contains(where: \.succeeded) {
        self.lastPushDeliveryError = nil
      }
      for result in current {
        self.pushTestResultsByChannelID[result.channelID] = result
      }
    }
    activePushDispatchTasks[taskID] = task
  }

  func waitForPendingPushDeliveriesForTesting() async {
    if let diskTask = diskSpaceCheckTask {
      await diskTask.value
    }
    let tasks = Array(activePushDispatchTasks.values)
    for task in tasks {
      await task.value
    }
  }

  private func recordPushCredentialFailure(
    _ failure: KeychainAccessFailure, for id: UUID, revision: UUID?
  ) {
    guard notificationsPush.credentialRevisions[id] == revision,
      pushNotificationSettings.channels.contains(where: { $0.id == id })
    else { return }
    pushCredentialFailures[id] = failure
  }

  private func resetPushCredentialState(for id: UUID) {
    notificationsPush.credentialRevisions.removeValue(forKey: id)
    pushCredentialFailures.removeValue(forKey: id)
    if pushTestResultsByChannelID[id]?.credentialFailure != nil {
      pushTestResultsByChannelID.removeValue(forKey: id)
    }
  }

  private func clearRestoredPushChannelHold(for id: UUID) {
    let removedHold = restoreSafetyHold.heldPushChannelIDs.remove(id) != nil
    let beforeCount = restoreSafetyHold.credentialsRequiringReentry.count
    restoreSafetyHold.credentialsRequiringReentry.removeAll {
      $0.kind == .pushChannelSecret && $0.targetID == id
    }
    if removedHold || restoreSafetyHold.credentialsRequiringReentry.count != beforeCount {
      restoreSafetyHold.save(to: userDefaults)
    }
  }

  /// Explicitly approves the inspected local Keychain destination for a restored push channel.
  @discardableResult
  func confirmRestoredPushChannelDestination(id: UUID, expectedFingerprint: String) -> Bool {
    guard !restoreSafetyHold.holdAllAfterCorruptState,
      !expectedFingerprint.isEmpty,
      let inspection = try? loadPushChannelDestinationInspection(for: id),
      inspection.canConfirmStoredDestination,
      inspection.approvalFingerprint == expectedFingerprint
    else {
      return false
    }
    clearRestoredPushChannelHold(for: id)
    return true
  }

  /// Loads a validated, redacted destination inspection without prefilling secrets.
  func loadPushChannelDestinationInspection(
    for channelID: UUID
  ) throws -> PushChannelDestinationInspection {
    guard let config = pushNotificationSettings.channels.first(where: { $0.id == channelID })
    else {
      throw PushDeliveryError.missingSecrets
    }
    guard let rawJSON = try pushSecretStore.loadSecret(forKey: channelID.uuidString) else {
      throw PushDeliveryError.missingSecrets
    }
    let secrets = try JSONDecoder().decode(PushChannelSecrets.self, from: Data(rawJSON.utf8))
    return try secrets.inspectDestination(
      channelID: config.id,
      kind: config.kind,
      ntfyAuthMode: config.ntfyAuthMode,
      rawSecretJSON: rawJSON
    )
  }

  /// Loads a redacted destination summary without prefilling secrets or altering failure state.
  func loadPushChannelDestinationSummary(for channelID: UUID) throws -> String {
    try loadPushChannelDestinationInspection(for: channelID).summary
  }

  func loadPushChannelSecrets(for channelID: UUID) throws -> PushChannelSecrets {
    do {
      guard let rawJSON = try pushSecretStore.loadSecret(forKey: channelID.uuidString) else {
        throw PushDeliveryError.missingSecrets
      }
      let secrets = try JSONDecoder().decode(PushChannelSecrets.self, from: Data(rawJSON.utf8))
      resetPushCredentialState(for: channelID)
      return secrets
    } catch {
      if pushNotificationSettings.channels.contains(where: { $0.id == channelID }) {
        notificationsPush.credentialRevisions.removeValue(forKey: channelID)
        pushCredentialFailures[channelID] =
          KeychainAccessFailure.classify(error)
          ?? KeychainAccessFailure(kind: .other, redactedMessage: error.localizedDescription)
      }
      throw error
    }
  }

  func savePushChannel(_ config: PushChannelConfig, secrets: PushChannelSecrets) throws {
    let encodedData = try JSONEncoder().encode(secrets)
    guard let encodedString = String(data: encodedData, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    try pushSecretStore.saveSecret(encodedString, forKey: config.id.uuidString)
    resetPushCredentialState(for: config.id)
    clearRestoredPushChannelHold(for: config.id)

    var nextSettings = pushNotificationSettings
    if let existingIndex = nextSettings.channels.firstIndex(where: { $0.id == config.id }) {
      nextSettings.channels[existingIndex] = config
    } else {
      nextSettings.channels.append(config)
    }
    pushNotificationSettings = nextSettings
  }

  /// Updates push channel metadata without reading or overwriting its Keychain secret.
  func savePushChannelMetadata(_ config: PushChannelConfig) {
    var nextSettings = pushNotificationSettings
    if let existingIndex = nextSettings.channels.firstIndex(where: { $0.id == config.id }) {
      nextSettings.channels[existingIndex] = config
    } else {
      nextSettings.channels.append(config)
    }
    pushNotificationSettings = nextSettings
  }

  /// Explicitly replaces push channel secrets (allowing ACL reset on denial) and saves metadata.
  func replacePushChannel(_ config: PushChannelConfig, secrets: PushChannelSecrets) throws {
    let encodedData = try JSONEncoder().encode(secrets)
    guard let encodedString = String(data: encodedData, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    try pushSecretStore.replaceSecret(encodedString, forKey: config.id.uuidString)
    resetPushCredentialState(for: config.id)
    clearRestoredPushChannelHold(for: config.id)

    var nextSettings = pushNotificationSettings
    if let existingIndex = nextSettings.channels.firstIndex(where: { $0.id == config.id }) {
      nextSettings.channels[existingIndex] = config
    } else {
      nextSettings.channels.append(config)
    }
    pushNotificationSettings = nextSettings
  }

  /// Performs one user-initiated Keychain read for a push channel's stored secrets.
  @discardableResult
  func retryPushChannelCredentialAccess(for channelID: UUID) -> Bool {
    guard let config = pushNotificationSettings.channels.first(where: { $0.id == channelID })
    else { return false }
    do {
      _ = try loadPushChannelSecrets(for: channelID)
      return true
    } catch {
      let failure =
        KeychainAccessFailure.classify(error)
        ?? KeychainAccessFailure(
          kind: .other,
          status: nil,
          redactedMessage: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        )
      pushCredentialFailures[channelID] = failure
      pushTestResultsByChannelID[channelID] = PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: failure.redactedMessage,
        timestamp: nowProvider(),
        credentialFailure: failure
      )
      showNotice(failure.redactedMessage, style: .error)
      return false
    }
  }

  func deletePushChannel(id: UUID) throws {
    try pushSecretStore.deleteSecret(forKey: id.uuidString)
    resetPushCredentialState(for: id)
    clearRestoredPushChannelHold(for: id)
    var nextSettings = pushNotificationSettings
    nextSettings.channels.removeAll { $0.id == id }
    pushNotificationSettings = nextSettings
    pushTestResultsByChannelID.removeValue(forKey: id)
    pushTestingChannelIDs.remove(id)
  }

  func setPushChannelEnabled(_ isEnabled: Bool, id: UUID) {
    var nextSettings = pushNotificationSettings
    guard let index = nextSettings.channels.firstIndex(where: { $0.id == id }) else { return }
    nextSettings.channels[index].isEnabled = isEnabled
    pushNotificationSettings = nextSettings
  }

  @discardableResult
  func sendTestPushNotification(for channelID: UUID) async -> PushDeliveryResult {
    guard let config = pushNotificationSettings.channels.first(where: { $0.id == channelID })
    else {
      return PushDeliveryResult(
        channelID: channelID,
        channelName: "",
        provider: .genericWebhook,
        succeeded: false,
        message: L10n.string("Push channel not found."),
        timestamp: nowProvider()
      )
    }
    if restoreSafetyHold.isPushChannelHeld(channelID) {
      let result = PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: config.kind.supportsDestinationConfirmation
          ? L10n.string(
            "Paused after restore. Enter fresh secrets or confirm its existing destination first."
          )
          : L10n.string("Paused after restore. Enter fresh secrets to resume this channel."),
        timestamp: nowProvider()
      )
      pushTestResultsByChannelID[config.id] = result
      return result
    }
    do {
      let secrets = try loadPushChannelSecrets(for: channelID)
      return await sendTestPushNotification(config: config, secrets: secrets)
    } catch {
      let failure = KeychainAccessFailure.classify(error)
      if let failure {
        pushCredentialFailures[config.id] = failure
      }
      let result = PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription),
        timestamp: nowProvider(),
        credentialFailure: failure
      )
      pushTestResultsByChannelID[config.id] = result
      return result
    }
  }

  @discardableResult
  func sendTestPushNotification(
    config: PushChannelConfig,
    secrets: PushChannelSecrets
  ) async -> PushDeliveryResult {
    pushTestingChannelIDs.insert(config.id)
    defer { pushTestingChannelIDs.remove(config.id) }
    let result = await pushDispatcher.sendTestNotification(
      config: config,
      secrets: secrets,
      serverName: selectedProfile.name,
      now: nowProvider()
    )
    pushTestResultsByChannelID[config.id] = result
    return result
  }

  @discardableResult
  func handleDroppedFileURLs(_ urls: [URL]) -> Bool {
    let torrentURLs = urls.filter { $0.pathExtension.lowercased() == "torrent" }
    guard !torrentURLs.isEmpty else { return false }
    enqueueTorrentFileURLs(torrentURLs, fromWatchFolder: false)
    return true
  }

  func handleIncomingURL(_ url: URL) {
    handleIncomingURLs([url])
  }

  func handleIncomingURLs(_ urls: [URL]) {
    guard !urls.isEmpty else { return }

    let hadOpenAddSheet = isMainWindowOpen && isAddTorrentSheetPresented
    let hadEmptyQueue = queuedAddTorrentRequests.isEmpty
    var didHotSwapMagnet = false

    for url in urls {
      if url.scheme?.lowercased() == PurePTURLRouter.scheme {
        switch PurePTURLRouter.parse(url) {
        case .success(.openMainWindow):
          requestMainWindowFocus()

        case .success(.openErrors):
          requestMainWindowFocus()
          selectSidebarFilter(.status(.errors))

        case .success(.openStatus):
          requestMainWindowFocus()
          cancelPendingFleetBrowserRowOpen()
          isFleetOverviewActive = false

        case .success(.openCreateTorrent):
          openCreateTorrentSheet()

        case .success(.openAddTorrent(let prefill)):
          let candidate = QueuedAddTorrentSource.urlPrefill(prefill)
          guard !isDuplicateQueuedRequest(candidate) else { continue }
          if hadOpenAddSheet, hadEmptyQueue, !didHotSwapMagnet {
            didHotSwapMagnet = true
            if pendingTorrentFromWatchFolder, let displacedFile = pendingTorrentFileURL {
              let displaced = QueuedAddTorrentSource.torrentFile(
                url: displacedFile.standardizedFileURL,
                fromWatchFolder: true
              )
              if !queuedAddTorrentRequests.contains(displaced) {
                queuedAddTorrentRequests.insert(displaced, at: 0)
              }
            }
            openAddTorrentSheet(urlPrefill: prefill)
          } else {
            queuedAddTorrentRequests.append(candidate)
          }

        case .failure(let error):
          let detail =
            (error as LocalizedError).errorDescription ?? error.localizedDescription
          showNotice(
            SensitiveTextRedactor.redactSensitiveText(detail),
            style: .warning
          )
        }
      } else if url.scheme?.lowercased() == "magnet" {
        let magnetString = url.absoluteString
        guard !magnetString.isEmpty else { continue }
        let candidate = QueuedAddTorrentSource.magnet(magnetString)
        guard !isDuplicateQueuedRequest(candidate) else { continue }

        if hadOpenAddSheet, hadEmptyQueue, !didHotSwapMagnet {
          didHotSwapMagnet = true
          if pendingTorrentFromWatchFolder, let displacedFile = pendingTorrentFileURL {
            let displaced = QueuedAddTorrentSource.torrentFile(
              url: displacedFile.standardizedFileURL,
              fromWatchFolder: true
            )
            if !queuedAddTorrentRequests.contains(displaced) {
              queuedAddTorrentRequests.insert(displaced, at: 0)
            }
          }
          openAddTorrentSheet(magnetURL: magnetString)
        } else {
          queuedAddTorrentRequests.append(candidate)
        }
      } else if url.isFileURL && url.pathExtension.lowercased() == "torrent" {
        let candidate = QueuedAddTorrentSource.torrentFile(
          url: url.standardizedFileURL,
          fromWatchFolder: false
        )
        guard !isDuplicateQueuedRequest(candidate) else { continue }
        if hadOpenAddSheet,
          hadEmptyQueue,
          !didHotSwapMagnet,
          pendingTorrentFileURL == nil,
          pendingMagnetURL == nil,
          pendingAddTorrentPrefill == nil,
          queuedAddTorrentRequests.isEmpty
        {
          openAddTorrentSheet(fileURL: url.standardizedFileURL, fromWatchFolder: false)
        } else {
          queuedAddTorrentRequests.append(candidate)
        }
      }
    }

    presentNextQueuedAddTorrentIfNeeded()
  }

  // MARK: - Local Daemon Helpers

  func checkLocalDaemonStatus() async {
    guard selectedProfile.isLocalTransmission else { return }
    localDaemonStatus = await DaemonManager.detectLocalDaemon()
  }

  func startLocalDaemonViaBrew() async {
    let epoch = connectionEpoch
    isStartingLocalDaemon = true
    defer { isStartingLocalDaemon = false }

    let result = await DaemonManager.startLocalServiceViaBrew()
    guard epoch == connectionEpoch else { return }
    if result.success {
      showNotice(L10n.string("Started local transmission-daemon via Homebrew"), style: .success)
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard epoch == connectionEpoch else { return }
      await checkLocalDaemonStatus()
      guard epoch == connectionEpoch else { return }
      await refresh(forceSessionFetch: true, forceFullSync: true)
    } else {
      showNotice(L10n.format("Could not start daemon: %@", result.output), style: .error)
    }
  }

  // MARK: - Local File Playback & Finder

  var isIINAInstalled: Bool {
    localFileOpener.isIINAInstalled
  }

  func resolveLocalBaseDirectory(for torrent: Torrent) -> URL? {
    LocalFilePathResolver.resolveBaseDirectory(
      downloadDir: torrent.downloadDir,
      profile: selectedProfile
    )
  }

  func resolveTorrentRootLocation(for torrent: Torrent) -> (targetURL: URL?, baseDirectory: URL)? {
    LocalFilePathResolver.resolveTorrentRoot(torrent: torrent, profile: selectedProfile)
  }

}
