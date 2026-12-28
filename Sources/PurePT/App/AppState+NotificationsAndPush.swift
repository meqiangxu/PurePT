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
    let settingsSnapshot = pushNotificationSettings
    let taskID = UUID()
    let task = Task { [weak self] in
      guard let self else { return }
      let results = await self.pushDispatcher.dispatch(events, settings: settingsSnapshot)
      await MainActor.run {
        self.activePushDispatchTasks.removeValue(forKey: taskID)
        guard !Task.isCancelled else { return }
        if let firstFailure = results.first(where: { !$0.succeeded }) {
          self.lastPushDeliveryError = firstFailure.message
        } else if results.contains(where: \.succeeded) {
          self.lastPushDeliveryError = nil
        }
        for result in results {
          self.pushTestResultsByChannelID[result.channelID] = result
        }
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

  func loadPushChannelSecrets(for channelID: UUID) throws -> PushChannelSecrets {
    guard let rawJSON = try pushSecretStore.loadSecret(forKey: channelID.uuidString),
      let data = rawJSON.data(using: .utf8)
    else {
      return PushChannelSecrets()
    }
    return try JSONDecoder().decode(PushChannelSecrets.self, from: data)
  }

  func savePushChannel(_ config: PushChannelConfig, secrets: PushChannelSecrets) throws {
    let encodedData = try JSONEncoder().encode(secrets)
    guard let encodedString = String(data: encodedData, encoding: .utf8) else {
      throw KeychainCredentialStoreError.invalidData
    }
    try pushSecretStore.saveSecret(encodedString, forKey: config.id.uuidString)

    var nextSettings = pushNotificationSettings
    if let existingIndex = nextSettings.channels.firstIndex(where: { $0.id == config.id }) {
      nextSettings.channels[existingIndex] = config
    } else {
      nextSettings.channels.append(config)
    }
    pushNotificationSettings = nextSettings
  }

  func deletePushChannel(id: UUID) throws {
    try pushSecretStore.deleteSecret(forKey: id.uuidString)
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
    do {
      let secrets = try loadPushChannelSecrets(for: channelID)
      return await sendTestPushNotification(config: config, secrets: secrets)
    } catch {
      let result = PushDeliveryResult(
        channelID: config.id,
        channelName: config.name,
        provider: config.kind,
        succeeded: false,
        message: SensitiveTextRedactor.redactSensitiveText(error.localizedDescription),
        timestamp: nowProvider()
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
