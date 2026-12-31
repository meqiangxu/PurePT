import Foundation
import Testing

@testable import PurePT
@testable import PurePTCore

private struct WaitTimeoutError: Error, CustomStringConvertible {
  let description: String
}

private actor HostRoutingRPCTransport: RPCTransport {
  private struct Waiter {
    let host: String
    let minCount: Int
    let continuation: CheckedContinuation<Void, Never>
  }

  private var requestCounts: [String: Int] = [:]
  private var torrentGetCounts: [String: Int] = [:]
  private var waiters: [UUID: Waiter] = [:]

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    let url = request.url ?? URL(fileURLWithPath: "/")
    let host = url.host ?? "unknown"
    requestCounts[host, default: 0] += 1

    var method = ""
    if let body = request.httpBody,
      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let rawMethod = json["method"] as? String
    {
      method = rawMethod
    }
    if method == "torrent-get" {
      torrentGetCounts[host, default: 0] += 1
      notifyWaiters(for: host)
    }

    let payload: [String: Any]
    switch method {
    case "session-get":
      payload = [
        "result": "success",
        "arguments": [
          "version": "4.0.5",
          "rpc-version": 17,
          "download-dir": "/downloads",
          "dht-enabled": false,
          "pex-enabled": false,
          "lpd-enabled": false,
        ],
      ]
    case "session-stats":
      payload = [
        "result": "success",
        "arguments": [
          "activeTorrentCount": 1,
          "pausedTorrentCount": 0,
          "torrentCount": 1,
          "downloadSpeed": 1024,
          "uploadSpeed": 2048,
          "cumulative-stats": [
            "uploadedBytes": 100,
            "downloadedBytes": 200,
            "filesAdded": 1,
            "sessionCount": 1,
            "secondsActive": 10,
          ],
          "current-stats": [
            "uploadedBytes": 50,
            "downloadedBytes": 100,
            "filesAdded": 1,
            "sessionCount": 1,
            "secondsActive": 5,
          ],
        ],
      ]
    default:
      // Return one active torrent so AppState.isPollingIdle stays false even when parallel
      // tests post app/window occlusion notifications on NotificationCenter.default.
      let activeTorrent: [String: Any] = [
        "id": 1,
        "name": "Active.Release",
        "status": 4,
        "percentDone": 0.5,
        "totalSize": 1000,
        "leftUntilDone": 500,
        "rateDownload": 1024,
        "rateUpload": 2048,
        "uploadRatio": 0.25,
        "uploadedEver": 250,
        "downloadedEver": 500,
        "eta": 1,
        "error": 0,
        "errorString": "",
        "downloadDir": "/downloads",
        "addedDate": 1_700_000_000,
        "trackerStats": [],
        "labels": [],
        "hashString": "0123456789abcdef0123456789abcdef01234567",
        "isPrivate": true,
        "sizeWhenDone": 1000,
        "recheckProgress": 0,
        "peersConnected": 1,
        "peersSendingToUs": 1,
        "peersGettingFromUs": 1,
        "secondsSeeding": 0,
        "secondsDownloading": 10,
        "doneDate": 0,
        "activityDate": 1_700_000_010,
      ]
      payload = [
        "result": "success",
        "arguments": ["torrents": [activeTorrent], "removed": []],
      ]
    }
    let data = try JSONSerialization.data(withJSONObject: payload)
    guard
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      throw URLError(.badServerResponse)
    }
    return (data, response)
  }

  func resetCounts() {
    requestCounts.removeAll()
    torrentGetCounts.removeAll()
  }

  func totalRequests(for host: String) -> Int {
    requestCounts[host] ?? 0
  }

  func torrentGetCount(for host: String) -> Int {
    torrentGetCounts[host] ?? 0
  }

  func waitForTorrentGets(host: String, atLeast target: Int, timeout: Duration = .seconds(10))
    async throws
  {
    if torrentGetCounts[host, default: 0] >= target {
      return
    }
    let waiterID = UUID()
    let reached = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitTorrentGetCount(id: waiterID, host: host, minCount: target)
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      self.cancelWaiter(id: waiterID)
      return first
    }
    if !reached {
      throw WaitTimeoutError(
        description:
          "Timed out waiting for \(host) torrent-get >= \(target); "
          + "requests=\(requestCounts), torrentGets=\(torrentGetCounts)"
      )
    }
  }

  private func awaitTorrentGetCount(id: UUID, host: String, minCount: Int) async {
    await withCheckedContinuation { continuation in
      if Task.isCancelled || torrentGetCounts[host, default: 0] >= minCount {
        continuation.resume()
        return
      }
      waiters[id] = Waiter(host: host, minCount: minCount, continuation: continuation)
    }
  }

  private func notifyWaiters(for host: String) {
    let count = torrentGetCounts[host, default: 0]
    let readyIDs = waiters.compactMap { id, waiter in
      (waiter.host == host && count >= waiter.minCount) ? id : nil
    }
    for id in readyIDs {
      if let waiter = waiters.removeValue(forKey: id) {
        waiter.continuation.resume()
      }
    }
  }

  private func cancelWaiter(id: UUID) {
    if let waiter = waiters.removeValue(forKey: id) {
      waiter.continuation.resume()
    }
  }
}

private actor FleetSleepGate {
  private struct ThresholdWaiter {
    let target: Int
    let continuation: CheckedContinuation<Void, Never>
  }

  private var sleepCount = 0
  private var sleepWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var countWaiters: [UUID: ThresholdWaiter] = [:]
  private var activeWaiters: [UUID: ThresholdWaiter] = [:]

  func sleep(_ duration: TimeInterval) async throws {
    sleepCount += 1
    notifyThresholdWaiters(&countWaiters, value: sleepCount)

    let sleeperID = UUID()
    try Task.checkCancellation()
    await withTaskCancellationHandler {
      await self.parkSleeper(id: sleeperID)
    } onCancel: {
      Task { await self.cancelSleeper(id: sleeperID) }
    }
    try Task.checkCancellation()
  }

  func waitForSleepCount(atLeast target: Int, timeout: Duration = .seconds(5)) async throws {
    if sleepCount >= target {
      return
    }
    let waiterID = UUID()
    let reached = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitSleepCount(id: waiterID, target: target)
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      self.cancelCountWaiter(id: waiterID)
      return first
    }
    if !reached {
      throw WaitTimeoutError(
        description: "Timed out waiting for FleetSleepGate count >= \(target); actual=\(sleepCount)"
      )
    }
  }

  func waitForActiveSleepers(atLeast target: Int, timeout: Duration = .seconds(5)) async throws {
    if sleepWaiters.count >= target {
      return
    }
    let waiterID = UUID()
    let reached = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await self.awaitActiveSleepers(id: waiterID, target: target)
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      self.cancelActiveWaiter(id: waiterID)
      return first
    }
    if !reached {
      throw WaitTimeoutError(
        description:
          "Timed out waiting for FleetSleepGate active sleepers >= \(target); "
          + "actual=\(sleepWaiters.count)"
      )
    }
  }

  func currentSleepCount() -> Int {
    sleepCount
  }

  func releaseAll() {
    let waiters = Array(sleepWaiters.values)
    sleepWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func parkSleeper(id: UUID) async {
    await withCheckedContinuation { continuation in
      if Task.isCancelled {
        continuation.resume()
        return
      }
      sleepWaiters[id] = continuation
      notifyThresholdWaiters(&activeWaiters, value: sleepWaiters.count)
    }
  }

  private func cancelSleeper(id: UUID) {
    if let waiter = sleepWaiters.removeValue(forKey: id) {
      waiter.resume()
    }
  }

  private func awaitSleepCount(id: UUID, target: Int) async {
    await withCheckedContinuation { continuation in
      if Task.isCancelled || sleepCount >= target {
        continuation.resume()
        return
      }
      countWaiters[id] = ThresholdWaiter(target: target, continuation: continuation)
    }
  }

  private func awaitActiveSleepers(id: UUID, target: Int) async {
    await withCheckedContinuation { continuation in
      if Task.isCancelled || sleepWaiters.count >= target {
        continuation.resume()
        return
      }
      activeWaiters[id] = ThresholdWaiter(target: target, continuation: continuation)
    }
  }

  private func cancelCountWaiter(id: UUID) {
    if let waiter = countWaiters.removeValue(forKey: id) {
      waiter.continuation.resume()
    }
  }

  private func cancelActiveWaiter(id: UUID) {
    if let waiter = activeWaiters.removeValue(forKey: id) {
      waiter.continuation.resume()
    }
  }

  private func notifyThresholdWaiters(_ waiters: inout [UUID: ThresholdWaiter], value: Int) {
    let readyIDs = waiters.compactMap { id, waiter in
      value >= waiter.target ? id : nil
    }
    for id in readyIDs {
      if let waiter = waiters.removeValue(forKey: id) {
        waiter.continuation.resume()
      }
    }
  }
}

private actor CountingRPCTransport: RPCTransport {
  private(set) var callCount = 0

  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    callCount += 1
    throw URLError(.notConnectedToInternet)
  }

  func currentCount() -> Int {
    callCount
  }
}

private actor CountingNotificationDeliverer: UserNotificationDelivering {
  private(set) var deliveredCount = 0

  func authorizationStatus() async -> NotificationAuthorizationState { .authorized }
  func requestAuthorization() async throws -> Bool { true }
  func deliver(_ payload: AppNotificationPayload) async throws {
    deliveredCount += 1
  }
  func currentCount() -> Int { deliveredCount }
}

@MainActor
private final class BackupTestUpdater: InAppUpdating {
  let isActive = true
  let canCheckForUpdates = true
  var automaticallyChecksForUpdates = true
  var updateCheckInterval: TimeInterval = 0
  var lastUpdateCheckDate: Date?
  var onStateChange: (@MainActor () -> Void)?
  func startIfNeeded() -> Bool { true }
  func checkForUpdates() { Issue.record("Unexpected update check") }
  func checkForUpdatesInBackground() { Issue.record("Unexpected update check") }
}

@Suite("SettingsBackupAppStateTests")
@MainActor
struct SettingsBackupAppStateTests {
  private static let testIterations = EncryptedArchiveContainer.minimumPBKDF2Iterations

  private func makeTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "purept-appstate-backup-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test("Restore from onboarding triggers zero outbound calls and persists hold across relaunch")
  func restoreHoldsPersistAcrossRelaunch() async throws {
    let tempDir = try makeTempDir("hold")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-hold")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups"))
    let rssFileURL = tempDir.appendingPathComponent("rss-feeds-v1.json")
    let profile = BackupServerProfile(
      id: UUID(),
      name: "Restored NAS",
      host: "10.0.0.5",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "user",
      downloadDirPresets: [],
      remotePathMappings: [],
      fleetMonitoringEnabled: true,
      engine: .transmission,
      hadStoredCredential: true
    )
    let feed = BackupRSSFeed(
      id: UUID(),
      name: "Restored Feed",
      redactedURLPreview: "https://tracker.example/rss",
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [],
      hadStoredFeedURL: true
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [profile],
      selectedProfileID: profile.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [feed],
      watchFolder: BackupWatchFolderSettings(
        isEnabled: true,
        folderPath: tempDir.path,
        importMode: "autoAdd",
        autoAddPaused: true
      ),
      notifications: NotificationSettings(isEnabled: true),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(autoCheckForUpdates: false),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#1",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let rpc = CountingRPCTransport()
    let notifier = CountingNotificationDeliverer()
    let appState = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: notifier,
      rssFileURL: rssFileURL,
      backupStorage: backupStorage
    )

    let updater = BackupTestUpdater()
    appState.inAppUpdater = updater
    appState.isUsingInAppUpdater = true
    let previewResult = await appState.previewSettingsRestore(
      at: archiveURL,
      password: "AppPassword#1"
    )
    let preview = try previewResult.get()
    let commitResult = await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: [],
      fromOnboarding: true
    )
    _ = try commitResult.get()

    appState.startPolling(initialManualRefresh: true)
    await appState.deliverNotifications([
      AppNotificationPayload(
        identifier: "n1",
        category: .downloadCompleted,
        title: "Test",
        subtitle: nil,
        body: "Should be held"
      )
    ])
    #expect(await rpc.currentCount() == 0)
    #expect(await notifier.currentCount() == 0)
    #expect(appState.restoreSafetyHold.isProfileHeld(profile.id))
    #expect(appState.restoreSafetyHold.isRSSFeedHeld(feed.id))
    #expect(appState.restoreSafetyHold.holdWatchFolder)
    #expect(appState.restoreSafetyHold.holdOutgoingNotifications)
    #expect(appState.hasCompletedOnboarding)
    #expect(!updater.automaticallyChecksForUpdates)

    let automation = PurePTAutomationService(
      store: appState.profileStore,
      backendFactory: { TorrentBackendFactory.makeBackend(profile: $0, transport: rpc) })
    do {
      _ = try await automation.getStatus()
      Issue.record("Unexpected automation access")
    } catch PurePTAutomationError.invalidArguments {
      // A restore hold rejects the operation before creating a connection.
    }
    #expect(await rpc.currentCount() == 0)
    let initialEpoch = appState.connectionEpoch
    #expect(initialEpoch > 0)
    let repeated = try await appState.previewSettingsRestore(
      at: archiveURL, password: "AppPassword#1"
    ).get()
    appState.startRSSPollingScheduler()
    defer { appState.stopPolling() }
    _ = try await appState.commitSettingsRestore(
      preview: repeated, conflictChoices: [:], acknowledgedWeakeningIDs: []
    ).get()
    #expect(appState.isRSSSchedulerRunning)
    #expect(appState.restoreSafetyHold.isProfileHeld(profile.id))
    #expect(appState.restoreSafetyHold.isRSSFeedHeld(feed.id))
    #expect(appState.restoreSafetyHold.holdWatchFolder)
    #expect(appState.restoreSafetyHold.holdOutgoingNotifications)

    appState.hasPendingRSSSave = true
    let unsaved = await appState.previewSettingsRestore(at: archiveURL, password: "AppPassword#1")
    if case .success = unsaved { Issue.record("Preview ignored unsaved RSS changes") }
    #expect(appState.hasPendingRSSSave)

    // Simulate relaunch on same isolated defaults.
    let relaunched = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: notifier,
      rssFileURL: rssFileURL,
      backupStorage: backupStorage
    )
    #expect(relaunched.restoreSafetyHold.isProfileHeld(profile.id))
    #expect(relaunched.restoreSafetyHold.isRSSFeedHeld(feed.id))
    #expect(relaunched.restoreSafetyHold.holdWatchFolder)
    #expect(relaunched.restoreSafetyHold.holdOutgoingNotifications)
    #expect(await rpc.currentCount() == 0)
  }

  @Test("Restore preserves in-memory password and Keychain secret for unchanged local profile")
  func restorePreservesExistingProfilePassword() async throws {
    let tempDir = try makeTempDir("preserve-pwd")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-preserve-pwd")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let existingProfile = ServerProfile(
      id: UUID(),
      name: "Existing Local",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "admin",
      password: "EXISTING_KEYCHAIN_SECRET"
    )
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try profileStore.upsertProfile(existingProfile, credentialUpdate: .set)
    profileStore.setSelectedProfileID(existingProfile.id)

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let incomingProfile = BackupServerProfile(
      id: UUID(),
      name: "New Remote",
      host: "remote.example.org",
      port: 443,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "remote",
      downloadDirPresets: [],
      remotePathMappings: [],
      fleetMonitoringEnabled: false,
      engine: .transmission,
      hadStoredCredential: true
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [incomingProfile],
      selectedProfileID: incomingProfile.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#2",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let appState = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss-feeds-v1.json"),
      backupStorage: backupStorage
    )
    let preview = try await appState.previewSettingsRestore(
      at: archiveURL,
      password: "AppPassword#2"
    ).get()
    _ = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: []
    ).get()

    let keptProfile = try #require(appState.profiles.first { $0.id == existingProfile.id })
    #expect(keptProfile.password == "EXISTING_KEYCHAIN_SECRET")
    #expect(try creds.loadPassword(for: existingProfile.id) == "EXISTING_KEYCHAIN_SECRET")
    let addedProfile = try #require(appState.profiles.first { $0.id == incomingProfile.id })
    #expect(addedProfile.password.isEmpty)
  }

  @Test("Reviewing a corrupt connection hold keeps RSS paused separately")
  func recoverCorruptHold() throws {
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "review-corrupt")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    defaults.set(Data("bad".utf8), forKey: AppPersistenceKeys.restoreSafetyHold)
    let state = AppState(userDefaults: defaults, autoStartPolling: false)
    let feed = RSSFeed(name: "News", redactedURLPreview: "https://example.org/rss")
    state.rssFeeds = [feed]
    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [state.selectedProfileID])
    #expect(!state.canPollAllEnabledRSSFeeds)
    #expect(!state.canPollRSSFeed(id: feed.id))
    state.restoreSafetyHold = RestoreSafetyHoldState.load(from: defaults)
    state.releaseRestoredConnectionsHold()
    let hold = RestoreSafetyHoldState.load(from: defaults)
    #expect(!hold.isProfileHeld(state.selectedProfileID))
    #expect(hold.isRSSFeedHeld(feed.id))
    state.releaseAllRestoredRSSFeedsHold()
    #expect(!RestoreSafetyHoldState.load(from: defaults).isRSSFeedHeld(feed.id))
  }

  @Test("Failed journal recovery pauses all categories and preserves the pending journal")
  func failedRecovery() async throws {
    let dir = try makeTempDir("journal")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "failed-recovery")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let storage = SettingsBackupStorage(directoryURL: dir)
    try FileManager.default.createDirectory(
      at: storage.rollbackDirectoryURL, withIntermediateDirectories: true)
    let journal = storage.rollbackDirectoryURL.appendingPathComponent(
      SettingsRestoreCommitter.journalFilename)
    try Data().write(to: journal)
    let state = AppState(userDefaults: defaults, autoStartPolling: false, backupStorage: storage)
    #expect(state.restoreSafetyHold.isProfileHeld(state.selectedProfileID))
    #expect(state.restoreSafetyHold.isRSSFeedHeld(UUID()))
    #expect(state.restoreSafetyHold.holdWatchFolder)
    #expect(state.restoreSafetyHold.holdOutgoingNotifications)
    #expect(FileManager.default.fileExists(atPath: journal.path))
  }

  @Test("Backup localization keys resolve across en, es, and zh-Hans")
  func localizationCoverageAcrossMacLocales() {
    let keys = [
      "Settings Backup & Restore",
      "Back up settings…",
      "Save encrypted copy…",
      "Test backup…",
      "Restore settings…",
      "Restore Settings from Backup…",
      "Post-restore safety hold active",
      "Paused after restore",
      "Paused after restore. Re-enter the feed URL or inspect and confirm the saved "
        + "source before polling.",
      "Review Source",
      "Post-restore source review",
      "Paused after restore. Re-enter the feed URL below and save, or inspect and "
        + "confirm the saved local Keychain source.",
      "Inspect Stored Source",
      "Confirm Stored Source",
      "The stored RSS feed URL changed before confirmation. Inspect it again.",
      "The stored RSS feed URL could not be confirmed. Inspect it again.",
    ]
    for mode in [
      AppLanguageMode.english, AppLanguageMode.spanish, AppLanguageMode.simplifiedChinese,
    ] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          let localized = L10n.string(key)
          #expect(!localized.isEmpty)
        }
        #expect(!L10n.format("Source fingerprint: %@", "abcdef123456").isEmpty)
        #expect(
          !L10n.format(
            "%lld RSS feed(s) remain paused until you re-enter the URL or inspect and confirm "
              + "the saved source in RSS Manager.",
            Int64(2)
          ).isEmpty
        )
      }
    }
  }

  private func makeAutomatedAppState(
    transport: any RPCTransport,
    defaults: UserDefaults,
    credentialStore: InMemoryCredentialStore,
    tempDir: URL,
    backupStorage: SettingsBackupStorage,
    fleetMonitor: FleetMonitor
  ) -> AppState {
    let state = AppState(
      transport: transport,
      userDefaults: defaults,
      autoStartPolling: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: credentialStore,
      rssFileURL: tempDir.appendingPathComponent("rss-feeds-v1.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    // Keep active polling at the configured interval even on headless runners.
    // Set the initial visibility directly so no manual refresh counts as a poll.
    state.isMenuBarPopoverVisible = true
    return state
  }

  private func seedMixedDefaults(
    defaults: UserDefaults,
    credentialStore: InMemoryCredentialStore,
    profileA: ServerProfile,
    profileB: ServerProfile
  ) throws {
    let store = PurePTStore(userDefaults: defaults, credentialStore: credentialStore)
    try store.upsertProfile(profileA, credentialUpdate: .set)
    try store.upsertProfile(profileB, credentialUpdate: .set)
    store.setSelectedProfileID(profileA.id)
    defaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)
    defaults.set(false, forKey: AppState.Keys.autoCheckForUpdates)
    defaults.set(PollingBackoffPolicy.minPollingInterval, forKey: AppState.Keys.pollingInterval)
    defaults.set(
      FleetMonitor.minPollingInterval,
      forKey: AppState.Keys.fleetPollingInterval
    )
  }

  @Test("Mixed restore keeps polling unchanged server B in Fleet and after selection")
  func mixedRestoreKeepsPollingUnaffectedServer() async throws {
    let tempDir = try makeTempDir("mixed-restore")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "mixed-restore-425")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let profileA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      password: "secretA",
      fleetMonitoringEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Local B",
      host: "b.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      password: "secretB",
      fleetMonitoringEnabled: true
    )
    try seedMixedDefaults(
      defaults: defaults,
      credentialStore: creds,
      profileA: profileA,
      profileB: profileB
    )

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let restoredA = BackupServerProfile(
      id: profileA.id,
      name: "Remote A (Restored)",
      host: "a.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      downloadDirPresets: [],
      remotePathMappings: [],
      fleetMonitoringEnabled: true,
      engine: .transmission,
      hadStoredCredential: true
    )
    let unchangedB = BackupServerProfile(
      id: profileB.id,
      name: "Local B",
      host: "b.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      downloadDirPresets: [],
      remotePathMappings: [],
      fleetMonitoringEnabled: true,
      engine: .transmission,
      hadStoredCredential: true
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [restoredA, unchangedB],
      selectedProfileID: profileA.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(
        pollingInterval: PollingBackoffPolicy.minPollingInterval,
        fleetPollingInterval: FleetMonitor.minPollingInterval,
        autoCheckForUpdates: false
      ),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#425",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let rpc = HostRoutingRPCTransport()
    let sleepGate = FleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: rpc,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepGate.sleep($0) }
    )
    let appState = makeAutomatedAppState(
      transport: rpc,
      defaults: defaults,
      credentialStore: creds,
      tempDir: tempDir,
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    defer { appState.stopPolling() }

    try await rpc.waitForTorrentGets(host: "a.local", atLeast: 1)
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 1)
    try await sleepGate.waitForSleepCount(atLeast: 1)
    #expect(appState.isPollingDesired)

    let preview = try await appState.previewSettingsRestore(
      at: archiveURL,
      password: "AppPassword#425"
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      if item.availableChoices.contains(.useBackup) {
        choices[item.id] = .useBackup
      }
    }
    _ = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: []
    ).get()

    await rpc.resetCounts()
    #expect(appState.restoreSafetyHold.isProfileHeld(profileA.id))
    #expect(!appState.restoreSafetyHold.isProfileHeld(profileB.id))
    #expect(appState.isPollingDesired)

    // B must keep receiving periodic Fleet updates while A is selected and held.
    let sleepBeforeFirst = await sleepGate.currentSleepCount()
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 1)
    try await sleepGate.waitForSleepCount(atLeast: sleepBeforeFirst + 1)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 2)
    try await sleepGate.waitForSleepCount(atLeast: sleepBeforeFirst + 2)
    #expect(await rpc.totalRequests(for: "a.local") == 0)

    // refreshNow() on held A must not issue requests or clear polling intent.
    appState.refreshNow()
    #expect(appState.isPollingDesired)
    #expect(!appState.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a.local") == 0)

    // Selecting B must start periodic active-profile polling, not just a one-off refresh.
    await rpc.resetCounts()
    appState.selectProfile(profileB.id)
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 2)
    #expect(appState.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a.local") == 0)

    // Switching back to held A keeps A disconnected with zero requests while B resumes Fleet.
    await rpc.resetCounts()
    let fleetSleepBeforeReturn = await sleepGate.currentSleepCount()
    appState.selectProfile(profileA.id)
    #expect(!appState.connectionState.isConnected)
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 1)
    try await sleepGate.waitForSleepCount(atLeast: fleetSleepBeforeReturn + 1)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "b.local", atLeast: 2)
    #expect(await rpc.totalRequests(for: "a.local") == 0)
  }

  @Test("Relaunch with held A still polls unchanged server B in Fleet and after selection")
  func relaunchWithHeldAKeepsPollingB() async throws {
    let tempDir = try makeTempDir("relaunch-held")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "relaunch-held-425")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let profileA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a-held.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      password: "secretA",
      fleetMonitoringEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Local B",
      host: "b-live.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      password: "secretB",
      fleetMonitoringEnabled: true
    )
    try seedMixedDefaults(
      defaults: defaults,
      credentialStore: creds,
      profileA: profileA,
      profileB: profileB
    )
    RestoreSafetyHoldState(heldProfileIDs: [profileA.id]).save(to: defaults)

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let rpc = HostRoutingRPCTransport()
    let sleepGate = FleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: rpc,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepGate.sleep($0) }
    )
    let relaunched = makeAutomatedAppState(
      transport: rpc,
      defaults: defaults,
      credentialStore: creds,
      tempDir: tempDir,
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    defer { relaunched.stopPolling() }

    // Fleet must periodically poll B while A stays held with zero requests.
    try await rpc.waitForTorrentGets(host: "b-live.local", atLeast: 1)
    try await sleepGate.waitForSleepCount(atLeast: 1)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "b-live.local", atLeast: 2)
    #expect(relaunched.isPollingDesired)
    #expect(!relaunched.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a-held.local") == 0)

    // Selecting B must promote to periodic active-profile polling.
    await rpc.resetCounts()
    relaunched.selectProfile(profileB.id)
    try await rpc.waitForTorrentGets(host: "b-live.local", atLeast: 2)
    #expect(relaunched.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a-held.local") == 0)
  }

  @Test("Mixed restore remapping selected A to held copy keeps polling unchanged B")
  func mixedRestoreKeepBothRemappedKeepsPollingB() async throws {
    let tempDir = try makeTempDir("restore-remap-a")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "restore-remap-a-425")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let profileA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a-orig.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      password: "secretA",
      fleetMonitoringEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Local B",
      host: "b-target.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      password: "secretB",
      fleetMonitoringEnabled: true
    )
    try seedMixedDefaults(
      defaults: defaults,
      credentialStore: creds,
      profileA: profileA,
      profileB: profileB
    )

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [
        BackupServerProfile(
          id: profileA.id,
          name: "Remote A (Collision)",
          host: "a-collision.local",
          port: 9091,
          rpcPath: "/transmission/rpc",
          useHTTPS: false,
          username: "userA",
          downloadDirPresets: [],
          remotePathMappings: [],
          fleetMonitoringEnabled: true,
          engine: .transmission,
          hadStoredCredential: true
        ),
        BackupServerProfile(
          id: profileB.id,
          name: "Local B",
          host: "b-target.local",
          port: 9092,
          rpcPath: "/transmission/rpc",
          useHTTPS: false,
          username: "userB",
          downloadDirPresets: [],
          remotePathMappings: [],
          fleetMonitoringEnabled: true,
          engine: .transmission,
          hadStoredCredential: true
        ),
      ],
      selectedProfileID: profileA.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(
        pollingInterval: PollingBackoffPolicy.minPollingInterval,
        fleetPollingInterval: FleetMonitor.minPollingInterval,
        autoCheckForUpdates: false
      ),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#425b",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let rpc = HostRoutingRPCTransport()
    let sleepGate = FleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: rpc,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepGate.sleep($0) }
    )
    let appState = makeAutomatedAppState(
      transport: rpc,
      defaults: defaults,
      credentialStore: creds,
      tempDir: tempDir,
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    defer { appState.stopPolling() }

    try await rpc.waitForTorrentGets(host: "a-orig.local", atLeast: 1)
    try await rpc.waitForTorrentGets(host: "b-target.local", atLeast: 1)
    try await sleepGate.waitForSleepCount(atLeast: 1)

    let preview = try await appState.previewSettingsRestore(
      at: archiveURL,
      password: "AppPassword#425b"
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      if item.availableChoices.contains(.keepBothRemapped) {
        choices[item.id] = .keepBothRemapped
      }
    }
    _ = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: []
    ).get()

    await rpc.resetCounts()
    let remappedID = appState.selectedProfileID
    #expect(remappedID != profileA.id)
    #expect(appState.restoreSafetyHold.isProfileHeld(remappedID))
    #expect(!appState.restoreSafetyHold.isProfileHeld(profileB.id))
    #expect(appState.isPollingDesired)
    #expect(!appState.connectionState.isConnected)

    try await sleepGate.waitForActiveSleepers(atLeast: 2)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "a-orig.local", atLeast: 1)
    try await rpc.waitForTorrentGets(host: "b-target.local", atLeast: 1)
    try await sleepGate.waitForActiveSleepers(atLeast: 2)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "a-orig.local", atLeast: 2)
    try await rpc.waitForTorrentGets(host: "b-target.local", atLeast: 2)
    #expect(await rpc.totalRequests(for: "a-collision.local") == 0)

    await rpc.resetCounts()
    appState.selectProfile(profileB.id)
    try await rpc.waitForTorrentGets(host: "b-target.local", atLeast: 2)
    #expect(appState.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a-collision.local") == 0)
  }

  @Test("Deferred launch promotion onto held A still polls unchanged B in Fleet")
  func deferredPromotionOntoHeldAKeepsPollingB() async throws {
    let tempDir = try makeTempDir("deferred-held")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "deferred-held-425")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let profileA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a-deferred.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      password: "secretA",
      fleetMonitoringEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Local B",
      host: "b-deferred.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      password: "secretB",
      fleetMonitoringEnabled: true
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.upsertProfile(profileB, credentialUpdate: .set)
    try store.upsertProfile(profileA, credentialUpdate: .set)
    // Start deferred AppState with B in memory while persisted selection points to held A.
    store.setSelectedProfileID(profileA.id)
    defaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)
    defaults.set(false, forKey: AppState.Keys.autoCheckForUpdates)
    defaults.set(PollingBackoffPolicy.minPollingInterval, forKey: AppState.Keys.pollingInterval)
    defaults.set(FleetMonitor.minPollingInterval, forKey: AppState.Keys.fleetPollingInterval)
    RestoreSafetyHoldState(heldProfileIDs: [profileA.id]).save(to: defaults)

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let rpc = HostRoutingRPCTransport()
    let sleepGate = FleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: rpc,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepGate.sleep($0) }
    )
    let appState = AppState(
      profiles: [profileB, profileA],
      selectedProfileID: profileB.id,
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: true,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss-feeds-v1.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    defer { appState.stopPolling() }

    appState.activateInteractiveSessionIfNeeded()
    #expect(appState.selectedProfileID == profileA.id)
    #expect(appState.isPollingDesired)
    #expect(!appState.connectionState.isConnected)

    try await rpc.waitForTorrentGets(host: "b-deferred.local", atLeast: 1)
    try await sleepGate.waitForActiveSleepers(atLeast: 1)
    await sleepGate.releaseAll()
    try await rpc.waitForTorrentGets(host: "b-deferred.local", atLeast: 2)
    #expect(await rpc.totalRequests(for: "a-deferred.local") == 0)
  }

  @Test("Restore adopting unheld B when selectedProfileID is unset starts polling B")
  func restoreAdoptingUnheldBWhenSelectionUnsetPollsB() async throws {
    let tempDir = try makeTempDir("restore-adopt-b")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "restore-adopt-b-425")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let profileA = ServerProfile(
      id: UUID(),
      name: "Remote A",
      host: "a-unset.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userA",
      password: "secretA",
      fleetMonitoringEnabled: true
    )
    let profileB = ServerProfile(
      id: UUID(),
      name: "Local B",
      host: "b-adopt.local",
      port: 9092,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "userB",
      password: "secretB",
      fleetMonitoringEnabled: true
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.upsertProfile(profileA, credentialUpdate: .set)
    try store.upsertProfile(profileB, credentialUpdate: .set)
    // Intentionally leave Keys.selectedProfileID unset so live.selectedProfileID is nil.
    defaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)
    defaults.set(false, forKey: AppState.Keys.autoCheckForUpdates)
    defaults.set(PollingBackoffPolicy.minPollingInterval, forKey: AppState.Keys.pollingInterval)
    defaults.set(FleetMonitor.minPollingInterval, forKey: AppState.Keys.fleetPollingInterval)

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups")
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [
        BackupServerProfile(
          id: profileA.id,
          name: "Remote A (Updated)",
          host: "a-unset.local",
          port: 9091,
          rpcPath: "/transmission/rpc",
          useHTTPS: false,
          username: "userA",
          downloadDirPresets: [],
          remotePathMappings: [],
          fleetMonitoringEnabled: true,
          engine: .transmission,
          hadStoredCredential: true
        ),
        BackupServerProfile(
          id: profileB.id,
          name: "Local B",
          host: "b-adopt.local",
          port: 9092,
          rpcPath: "/transmission/rpc",
          useHTTPS: false,
          username: "userB",
          downloadDirPresets: [],
          remotePathMappings: [],
          fleetMonitoringEnabled: true,
          engine: .transmission,
          hadStoredCredential: true
        ),
      ],
      selectedProfileID: profileB.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(
        pollingInterval: PollingBackoffPolicy.minPollingInterval,
        fleetPollingInterval: FleetMonitor.minPollingInterval,
        autoCheckForUpdates: false
      ),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#425c",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let rpc = HostRoutingRPCTransport()
    let sleepGate = FleetSleepGate()
    let fleetMonitor = FleetMonitor(
      transport: rpc,
      requestTimeout: 2.0,
      sleepHandler: { try await sleepGate.sleep($0) }
    )
    let appState = makeAutomatedAppState(
      transport: rpc,
      defaults: defaults,
      credentialStore: creds,
      tempDir: tempDir,
      backupStorage: backupStorage,
      fleetMonitor: fleetMonitor
    )
    defer { appState.stopPolling() }

    #expect(appState.selectedProfileID == profileA.id)
    try await rpc.waitForTorrentGets(host: "a-unset.local", atLeast: 1)
    try await rpc.waitForTorrentGets(host: "b-adopt.local", atLeast: 1)

    let preview = try await appState.previewSettingsRestore(
      at: archiveURL,
      password: "AppPassword#425c"
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      if item.availableChoices.contains(.useBackup) {
        choices[item.id] = .useBackup
      }
    }
    _ = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: []
    ).get()

    await rpc.resetCounts()
    #expect(appState.selectedProfileID == profileB.id)
    #expect(appState.restoreSafetyHold.isProfileHeld(profileA.id))
    #expect(!appState.restoreSafetyHold.isProfileHeld(profileB.id))
    #expect(appState.isPollingDesired)

    try await rpc.waitForTorrentGets(host: "b-adopt.local", atLeast: 2)
    #expect(appState.connectionState.isConnected)
    #expect(await rpc.totalRequests(for: "a-unset.local") == 0)
  }

  private actor RecordingWebhookTransport: PushHTTPTransport {
    private var requestedURLs: [String] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let urlString = request.url?.absoluteString ?? ""
      requestedURLs.append(urlString)
      let response =
        HTTPURLResponse(
          url: request.url ?? URL(fileURLWithPath: "/"),
          statusCode: 200,
          httpVersion: nil,
          headerFields: nil
        ) ?? URLResponse()
      return (Data("{}".utf8), response)
    }

    func allURLs() -> [String] { requestedURLs }
    func reset() { requestedURLs.removeAll() }
  }

  @Test("Restored push channel never dispatches to edited or orphaned recipient after relaunch")
  func restoredPushChannelBlocksUnrelatedRecipient() async throws {
    let tempDir = try makeTempDir("push-reused-uuid")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-push-reused-uuid")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let pushSecrets = InMemoryCredentialStore()
    let pushTransport = RecordingWebhookTransport()
    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups", isDirectory: true)
    )
    let rssFileURL = tempDir.appendingPathComponent("rss-feeds.json")

    func makeState() -> AppState {
      AppState(
        transport: CountingRPCTransport(),
        userDefaults: defaults,
        autoStartPolling: false,
        notificationDeliverer: CountingNotificationDeliverer(),
        credentialStore: creds,
        rssCredentialStore: creds,
        rssFileURL: rssFileURL,
        pushSecretStore: pushSecrets,
        pushTransport: pushTransport,
        backupStorage: backupStorage
      )
    }

    let channelID = UUID()
    let recipientAURL = "https://recipient-a.example.invalid/hook/token-a"
    let recipientBURL = "https://recipient-b.example.invalid/hook/token-b"
    let recipientASecrets = PushChannelSecrets(
      webhookURL: recipientAURL,
      webhookCustomHeaders: [PushWebhookHeader(name: "X-Target", value: "alpha")]
    )
    let recipientBSecrets = PushChannelSecrets(
      webhookURL: recipientBURL,
      webhookCustomHeaders: [PushWebhookHeader(name: "X-Target", value: "beta")]
    )

    let initialState = makeState()
    let originalChannel = PushChannelConfig(
      id: channelID,
      name: "Recipient A",
      kind: .genericWebhook,
      isEnabled: true,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{\"recipient\":\"a\",\"title\":\"{{title}}\"}"
    )
    initialState.pushNotificationSettings.isEnabled = true
    try initialState.savePushChannel(originalChannel, secrets: recipientASecrets)
    _ = try await initialState.createSettingsBackup(
      password: "PushPassword#1", iterations: Self.testIterations
    ).get()
    let activeAURL = try #require(backupStorage.activeArchiveURL())
    let backupAURL = tempDir.appendingPathComponent("backup-a.pureptbackup")
    try FileManager.default.copyItem(at: activeAURL, to: backupAURL)

    // Edit same UUID to point to recipient B with changed name and template.
    let editedChannel = PushChannelConfig(
      id: channelID,
      name: "Recipient B",
      kind: .genericWebhook,
      isEnabled: true,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{\"recipient\":\"b\",\"title\":\"{{title}}\"}"
    )
    try initialState.savePushChannel(editedChannel, secrets: recipientBSecrets)
    let savedBSecretJSON = try #require(try pushSecrets.loadSecret(forKey: channelID.uuidString))

    // Restore backup A with Use Backup.
    let preview = try await initialState.previewSettingsRestore(
      at: backupAURL, password: "PushPassword#1"
    ).get()
    _ = try await initialState.commitSettingsRestore(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()

    #expect(initialState.restoreSafetyHold.holdOutgoingNotifications)
    #expect(initialState.restoreSafetyHold.isPushChannelHeld(channelID))
    #expect(try pushSecrets.loadSecret(forKey: channelID.uuidString) == savedBSecretJSON)

    // Relaunch and release global notification hold.
    let relaunched = makeState()
    #expect(relaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    relaunched.releaseRestoredNotificationsHold()
    #expect(!relaunched.restoreSafetyHold.holdOutgoingNotifications)
    #expect(relaunched.restoreSafetyHold.isPushChannelHeld(channelID))

    // Repeat import before metadata edits is matched, idempotent, and keeps hold + Keychain.
    let repeatPreview = try await relaunched.previewSettingsRestore(
      at: backupAURL, password: "PushPassword#1"
    ).get()
    #expect(repeatPreview.diffItems.first { $0.id == "pushNotifications" }?.status == .matched)
    _ = try await relaunched.commitSettingsRestore(
      preview: repeatPreview, conflictChoices: [:], acknowledgedWeakeningIDs: []
    ).get()
    #expect(relaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    #expect(try pushSecrets.loadSecret(forKey: channelID.uuidString) == savedBSecretJSON)

    // Metadata edits, toggling enabled, and test send must neither clear hold nor reach B.
    relaunched.setPushChannelEnabled(false, id: channelID)
    relaunched.setPushChannelEnabled(true, id: channelID)
    var renamed = originalChannel
    renamed.name = "Renamed Still Held"
    relaunched.savePushChannelMetadata(renamed)
    #expect(relaunched.restoreSafetyHold.isPushChannelHeld(channelID))

    let event = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: UUID(),
      serverName: "TestServer",
      torrentName: "Example.Torrent",
      title: "Done",
      subtitle: "TestServer",
      body: "Completed"
    )
    relaunched.enqueuePushEvents([event])
    await relaunched.waitForPendingPushDeliveriesForTesting()
    let testResult = await relaunched.sendTestPushNotification(for: channelID)
    #expect(!testResult.succeeded)
    #expect(await pushTransport.allURLs().isEmpty)

    // Saving fresh secrets releases the hold and delivers strictly to recipient A.
    try relaunched.savePushChannel(originalChannel, secrets: recipientASecrets)
    #expect(!relaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    relaunched.enqueuePushEvents([event])
    await relaunched.waitForPendingPushDeliveriesForTesting()
    let urlsAfterFreshSecrets = await pushTransport.allURLs()
    #expect(urlsAfterFreshSecrets == [recipientAURL])
    #expect(!urlsAfterFreshSecrets.contains { $0.contains("recipient-b") })

    // Orphaned Keychain item scenario: remove channel via restore, then restore backup A again.
    await pushTransport.reset()
    let emptyPayload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(isEnabled: false, channels: []),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let emptyStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("empty-backups", isDirectory: true)
    )
    _ = try emptyStorage.writeAndVerifyGeneration(
      payload: emptyPayload, password: "PushPassword#1", iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let emptyArchiveURL = try #require(emptyStorage.activeArchiveURL())
    let removePreview = try await relaunched.previewSettingsRestore(
      at: emptyArchiveURL, password: "PushPassword#1"
    ).get()
    _ = try await relaunched.commitSettingsRestore(
      preview: removePreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    try pushSecrets.saveSecret(savedBSecretJSON, forKey: channelID.uuidString)

    let restoreOrphanPreview = try await relaunched.previewSettingsRestore(
      at: backupAURL, password: "PushPassword#1"
    ).get()
    _ = try await relaunched.commitSettingsRestore(
      preview: restoreOrphanPreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    let orphanRelaunched = makeState()
    #expect(orphanRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    orphanRelaunched.releaseRestoredNotificationsHold()
    orphanRelaunched.enqueuePushEvents([event])
    await orphanRelaunched.waitForPendingPushDeliveriesForTesting()
    #expect(await pushTransport.allURLs().isEmpty)

    // Summary redacts path/token/headers and requires fresh entry (never confirms by origin only).
    let inspection = try orphanRelaunched.loadPushChannelDestinationInspection(for: channelID)
    #expect(inspection.summary.contains("https://recipient-b.example.invalid"))
    #expect(!inspection.summary.contains("token-b"))
    #expect(!inspection.summary.contains("beta"))
    #expect(!inspection.canConfirmStoredDestination)
    #expect(inspection.approvalFingerprint == nil)
    let rawOrphanB = try #require(try pushSecrets.loadSecret(forKey: channelID.uuidString))
    let computedOrphanFP = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: channelID,
      kind: .genericWebhook,
      ntfyAuthMode: .none,
      rawSecretJSON: rawOrphanB
    )
    #expect(
      !orphanRelaunched.confirmRestoredPushChannelDestination(
        id: channelID, expectedFingerprint: "stale-fingerprint"
      )
    )
    #expect(
      !orphanRelaunched.confirmRestoredPushChannelDestination(
        id: channelID, expectedFingerprint: computedOrphanFP
      )
    )
    #expect(orphanRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    orphanRelaunched.enqueuePushEvents([event])
    await orphanRelaunched.waitForPendingPushDeliveriesForTesting()
    #expect(await pushTransport.allURLs().isEmpty)

    // Corrupt safety hold recovery keeps push channels held and blocks confirmation.
    defaults.set(Data("{corrupt".utf8), forKey: AppPersistenceKeys.restoreSafetyHold)
    let corruptRelaunched = makeState()
    await corruptRelaunched.waitForInitialRSSLoad()
    #expect(corruptRelaunched.restoreSafetyHold.holdAllAfterCorruptState)
    #expect(corruptRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    #expect(
      !corruptRelaunched.confirmRestoredPushChannelDestination(
        id: channelID, expectedFingerprint: computedOrphanFP
      )
    )
    #expect(corruptRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    corruptRelaunched.releaseRestoredConnectionsHold()
    corruptRelaunched.releaseRestoredNotificationsHold()
    #expect(!corruptRelaunched.restoreSafetyHold.holdAllAfterCorruptState)
    #expect(!corruptRelaunched.restoreSafetyHold.holdOutgoingNotifications)
    #expect(corruptRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))

    // Entering fresh secrets releases the hold and dispatches strictly to the entered URL.
    try corruptRelaunched.savePushChannel(originalChannel, secrets: recipientASecrets)
    #expect(!corruptRelaunched.restoreSafetyHold.isPushChannelHeld(channelID))
    corruptRelaunched.enqueuePushEvents([event])
    await corruptRelaunched.waitForPendingPushDeliveriesForTesting()
    #expect(await pushTransport.allURLs() == [recipientAURL])
  }

  private actor RecordingPushRequestTransport: PushHTTPTransport {
    struct RecordedRequest: Sendable {
      let url: String
      let body: String
    }

    private var requests: [RecordedRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let urlString = request.url?.absoluteString ?? ""
      let bodyString = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      requests.append(RecordedRequest(url: urlString, body: bodyString))
      let response =
        HTTPURLResponse(
          url: request.url ?? URL(fileURLWithPath: "/"),
          statusCode: 200,
          httpVersion: nil,
          headerFields: nil
        ) ?? URLResponse()
      return (Data("{\"ok\":true}".utf8), response)
    }

    func allRequests() -> [RecordedRequest] { requests }
    func reset() { requests.removeAll() }
  }

  @Test(
    "Restored Telegram, mismatched provider, and swapped Keychain channels stay held (#491)"
  )
  func restoredUnverifiableOrChangedPushChannelsStayHeld() async throws {
    let tempDir = try makeTempDir("push-issue-491")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-push-issue-491")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let creds = InMemoryCredentialStore()
    let pushSecrets = InMemoryCredentialStore()
    let transport = RecordingPushRequestTransport()
    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups", isDirectory: true)
    )
    let rssFileURL = tempDir.appendingPathComponent("rss-feeds.json")

    func makeState() -> AppState {
      AppState(
        transport: CountingRPCTransport(),
        userDefaults: defaults,
        autoStartPolling: false,
        notificationDeliverer: CountingNotificationDeliverer(),
        credentialStore: creds,
        rssCredentialStore: creds,
        rssFileURL: rssFileURL,
        pushSecretStore: pushSecrets,
        pushTransport: transport,
        backupStorage: backupStorage
      )
    }

    let event = PushNotificationEvent(
      eventType: .downloadCompleted,
      severity: .info,
      serverID: UUID(),
      serverName: "TestServer",
      torrentName: "Example.Torrent",
      title: "Done",
      subtitle: "TestServer",
      body: "Completed"
    )

    // 1. Two Telegram chat IDs: restore chat A over local chat B.
    let tgID = UUID()
    let tgChannel = PushChannelConfig(id: tgID, name: "TG Alerts", kind: .telegram, isEnabled: true)
    let chatASecrets = PushChannelSecrets(
      telegramBotToken: "111111:TOKEN_CHAT_A", telegramChatID: "100001"
    )
    let chatBSecrets = PushChannelSecrets(
      telegramBotToken: "111111:TOKEN_CHAT_A", telegramChatID: "200002"
    )

    let state = makeState()
    state.pushNotificationSettings.isEnabled = true
    try state.savePushChannel(tgChannel, secrets: chatASecrets)
    _ = try await state.createSettingsBackup(
      password: "PushPassword#1", iterations: Self.testIterations
    ).get()
    let tgBackupURL = tempDir.appendingPathComponent("tg-a.pureptbackup")
    try FileManager.default.copyItem(
      at: try #require(backupStorage.activeArchiveURL()), to: tgBackupURL)

    // Replace local channel with chat B (distinct metadata) and restore backup A.
    let tgChannelB = PushChannelConfig(
      id: tgID, name: "TG Chat B", kind: .telegram, isEnabled: true
    )
    try state.savePushChannel(tgChannelB, secrets: chatBSecrets)
    let tgPreview = try await state.previewSettingsRestore(
      at: tgBackupURL, password: "PushPassword#1"
    ).get()
    #expect(tgPreview.diffItems.first { $0.id == "pushNotifications" }?.status == .conflicting)
    _ = try await state.commitSettingsRestore(
      preview: tgPreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    state.releaseRestoredNotificationsHold()
    #expect(state.restoreSafetyHold.isPushChannelHeld(tgID))

    let tgInspection = try state.loadPushChannelDestinationInspection(for: tgID)
    #expect(!tgInspection.canConfirmStoredDestination)
    #expect(tgInspection.approvalFingerprint == nil)
    #expect(!tgInspection.summary.contains("TOKEN_CHAT_A"))
    #expect(!tgInspection.summary.contains("200002"))

    let rawChatB = try #require(try pushSecrets.loadSecret(forKey: tgID.uuidString))
    let forgedFingerprint = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: tgID, kind: .telegram, ntfyAuthMode: .none, rawSecretJSON: rawChatB
    )
    #expect(
      !state.confirmRestoredPushChannelDestination(id: tgID, expectedFingerprint: forgedFingerprint)
    )
    #expect(!state.confirmRestoredPushChannelDestination(id: tgID, expectedFingerprint: ""))
    #expect(state.restoreSafetyHold.isPushChannelHeld(tgID))
    #expect(
      state.restoreSafetyHold.credentialsRequiringReentry.contains {
        $0.kind == .pushChannelSecret && $0.targetID == tgID
      }
    )

    state.enqueuePushEvents([event])
    await state.waitForPendingPushDeliveriesForTesting()
    #expect(await transport.allRequests().isEmpty)

    // Fresh entry releases hold and delivers strictly to chat A.
    try state.savePushChannel(tgChannel, secrets: chatASecrets)
    #expect(!state.restoreSafetyHold.isPushChannelHeld(tgID))
    state.enqueuePushEvents([event])
    await state.waitForPendingPushDeliveriesForTesting()
    let tgRequests = await transport.allRequests()
    #expect(tgRequests.count == 1)
    #expect(tgRequests.first?.body.contains("100001") == true)
    #expect(tgRequests.first?.body.contains("200002") == false)

    // 2. Provider mismatch and ntfy auth mode mismatch fail inspection and confirmation.
    await transport.reset()
    let mismatchID = UUID()
    let webhookChannel = PushChannelConfig(
      id: mismatchID, name: "Hook", kind: .genericWebhook, isEnabled: true
    )
    let ntfyBasicChannel = PushChannelConfig(
      id: UUID(), name: "Ntfy", kind: .ntfy, isEnabled: true, ntfyAuthMode: .basic
    )
    let mismatchState = makeState()
    mismatchState.pushNotificationSettings.isEnabled = true
    mismatchState.pushNotificationSettings.channels = [webhookChannel, ntfyBasicChannel]
    mismatchState.restoreSafetyHold.heldPushChannelIDs = [webhookChannel.id, ntfyBasicChannel.id]
    try pushSecrets.saveSecret(
      String(decoding: try JSONEncoder().encode(chatASecrets), as: UTF8.self),
      forKey: webhookChannel.id.uuidString
    )
    let ntfyBearerOnly = PushChannelSecrets(
      ntfyServerURL: "https://ntfy.example.invalid",
      ntfyTopic: "alerts",
      ntfyPasswordOrToken: "bearer-only-token"
    )
    try pushSecrets.saveSecret(
      String(decoding: try JSONEncoder().encode(ntfyBearerOnly), as: UTF8.self),
      forKey: ntfyBasicChannel.id.uuidString
    )

    #expect(throws: PushDeliveryError.self) {
      try mismatchState.loadPushChannelDestinationInspection(for: webhookChannel.id)
    }
    #expect(throws: PushDeliveryError.self) {
      try mismatchState.loadPushChannelDestinationInspection(for: ntfyBasicChannel.id)
    }
    let mismatchedRaw = try #require(
      try pushSecrets.loadSecret(forKey: webhookChannel.id.uuidString))
    let mismatchFP = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: webhookChannel.id,
      kind: .genericWebhook,
      ntfyAuthMode: .none,
      rawSecretJSON: mismatchedRaw
    )
    #expect(
      !mismatchState.confirmRestoredPushChannelDestination(
        id: webhookChannel.id, expectedFingerprint: mismatchFP
      )
    )
    #expect(mismatchState.restoreSafetyHold.isPushChannelHeld(webhookChannel.id))
    #expect(mismatchState.restoreSafetyHold.isPushChannelHeld(ntfyBasicChannel.id))

    // 3. Same-origin webhook, default-server Bark, and default-server ntfy all stay held
    //    when restoring backup A over local B and inspecting only the redacted origin summary.
    let hookA = PushChannelSecrets(webhookURL: "https://hooks.example.invalid/hook-a")
    let hookB = PushChannelSecrets(webhookURL: "https://hooks.example.invalid/hook-b")
    let hookRawA = String(decoding: try JSONEncoder().encode(hookA), as: UTF8.self)
    let hookRawB = String(decoding: try JSONEncoder().encode(hookB), as: UTF8.self)
    let hookFPA = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: webhookChannel.id,
      kind: .genericWebhook,
      ntfyAuthMode: .none,
      rawSecretJSON: hookRawA
    )
    let hookFPB = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: webhookChannel.id,
      kind: .genericWebhook,
      ntfyAuthMode: .none,
      rawSecretJSON: hookRawB
    )
    #expect(hookFPA != hookFPB)

    // Store hook B after simulating an inspection of hook A.
    try pushSecrets.saveSecret(hookRawA, forKey: webhookChannel.id.uuidString)
    let inspectionA = try mismatchState.loadPushChannelDestinationInspection(for: webhookChannel.id)
    #expect(!inspectionA.canConfirmStoredDestination)
    #expect(inspectionA.approvalFingerprint == nil)

    try pushSecrets.saveSecret(hookRawB, forKey: webhookChannel.id.uuidString)
    let inspectionB = try mismatchState.loadPushChannelDestinationInspection(for: webhookChannel.id)
    #expect(inspectionA.summary == inspectionB.summary)
    #expect(!inspectionB.canConfirmStoredDestination)
    #expect(inspectionB.approvalFingerprint == nil)
    #expect(
      !mismatchState.confirmRestoredPushChannelDestination(
        id: webhookChannel.id, expectedFingerprint: hookFPA
      )
    )
    #expect(
      !mismatchState.confirmRestoredPushChannelDestination(
        id: webhookChannel.id, expectedFingerprint: hookFPB
      )
    )
    #expect(mismatchState.restoreSafetyHold.isPushChannelHeld(webhookChannel.id))

    // Restore-A-over-B for default-server Bark (api.day.app) and ntfy (ntfy.sh).
    let barkID = UUID()
    let barkBackupChannel = PushChannelConfig(
      id: barkID, name: "Bark A", kind: .bark, isEnabled: true
    )
    let barkLocalChannel = PushChannelConfig(
      id: barkID, name: "Bark B", kind: .bark, isEnabled: true
    )
    let barkA = PushChannelSecrets(barkServerURL: "https://api.day.app", barkDeviceKey: "DEV_A")
    let barkB = PushChannelSecrets(barkServerURL: "https://api.day.app", barkDeviceKey: "DEV_B")

    let ntfyID = UUID()
    let ntfyBackupChannel = PushChannelConfig(
      id: ntfyID, name: "ntfy A", kind: .ntfy, isEnabled: true
    )
    let ntfyLocalChannel = PushChannelConfig(
      id: ntfyID, name: "ntfy B", kind: .ntfy, isEnabled: true
    )
    let ntfyA = PushChannelSecrets(ntfyServerURL: "https://ntfy.sh", ntfyTopic: "topic-a")
    let ntfyB = PushChannelSecrets(ntfyServerURL: "https://ntfy.sh", ntfyTopic: "topic-b")

    let originState = makeState()
    originState.pushNotificationSettings.isEnabled = true
    originState.pushNotificationSettings.channels = []
    try originState.savePushChannel(barkBackupChannel, secrets: barkA)
    try originState.savePushChannel(ntfyBackupChannel, secrets: ntfyA)
    _ = try await originState.createSettingsBackup(
      password: "PushPassword#1", iterations: Self.testIterations
    ).get()
    let originBackupURL = tempDir.appendingPathComponent("origin-a.pureptbackup")
    try FileManager.default.copyItem(
      at: try #require(backupStorage.activeArchiveURL()), to: originBackupURL
    )

    try originState.savePushChannel(barkLocalChannel, secrets: barkB)
    try originState.savePushChannel(ntfyLocalChannel, secrets: ntfyB)
    let originPreview = try await originState.previewSettingsRestore(
      at: originBackupURL, password: "PushPassword#1"
    ).get()
    #expect(originPreview.diffItems.first { $0.id == "pushNotifications" }?.status == .conflicting)
    _ = try await originState.commitSettingsRestore(
      preview: originPreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    originState.releaseRestoredNotificationsHold()

    for (channelID, kind) in [(barkID, PushProviderKind.bark), (ntfyID, .ntfy)] {
      #expect(originState.restoreSafetyHold.isPushChannelHeld(channelID))
      let inspected = try originState.loadPushChannelDestinationInspection(for: channelID)
      #expect(!inspected.canConfirmStoredDestination)
      #expect(inspected.approvalFingerprint == nil)
      let raw = try #require(try pushSecrets.loadSecret(forKey: channelID.uuidString))
      let forged = PushChannelSecrets.destinationApprovalFingerprint(
        channelID: channelID, kind: kind, ntfyAuthMode: .none, rawSecretJSON: raw
      )
      #expect(
        !originState.confirmRestoredPushChannelDestination(
          id: channelID, expectedFingerprint: forged
        )
      )
      #expect(originState.restoreSafetyHold.isPushChannelHeld(channelID))
    }

    await transport.reset()
    originState.enqueuePushEvents([event])
    await originState.waitForPendingPushDeliveriesForTesting()
    #expect(await transport.allRequests().isEmpty)

    // Saving fresh secrets releases the hold and dispatches strictly to A.
    try originState.savePushChannel(barkBackupChannel, secrets: barkA)
    try originState.savePushChannel(ntfyBackupChannel, secrets: ntfyA)
    #expect(!originState.restoreSafetyHold.isPushChannelHeld(barkID))
    #expect(!originState.restoreSafetyHold.isPushChannelHeld(ntfyID))
    originState.enqueuePushEvents([event])
    await originState.waitForPendingPushDeliveriesForTesting()
    let delivered = await transport.allRequests()
    #expect(delivered.contains { $0.url == "https://ntfy.sh/topic-a" })
    #expect(!delivered.contains { $0.url.contains("topic-b") })
    #expect(delivered.contains { $0.body.contains("DEV_A") })
    #expect(!delivered.contains { $0.body.contains("DEV_B") })
  }

  private final class ACLDeniedSavePushSecretStore: PushSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var denySaveKeys: Set<String> = []
    private(set) var replaceCallCount = 0

    func seed(_ value: String, forKey key: String, denySave: Bool) {
      lock.withLock {
        storage[key] = value
        if denySave { denySaveKeys.insert(key) }
      }
    }

    func loadSecret(forKey key: String) throws -> String? {
      try lock.withLock {
        if denySaveKeys.contains(key) {
          throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
        }
        return storage[key]
      }
    }

    func saveSecret(_ secret: String, forKey key: String) throws {
      try lock.withLock {
        if denySaveKeys.contains(key) {
          throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
        }
        storage[key] = secret
      }
    }

    func replaceSecret(_ secret: String, forKey key: String) throws {
      lock.withLock {
        replaceCallCount += 1
        denySaveKeys.remove(key)
        storage[key] = secret
      }
    }

    func deleteSecret(forKey key: String) throws {
      lock.withLock {
        storage.removeValue(forKey: key)
        denySaveKeys.remove(key)
      }
    }
  }

  @Test("Preview credential list and ACL-denied held channel replacement stay aligned")
  func previewCredentialsAndACLDeniedReplacement() async throws {
    let channelChanged = PushChannelConfig(
      id: UUID(), name: "Changed", kind: .genericWebhook, isEnabled: true
    )
    let channelSecretMatch = PushChannelConfig(
      id: UUID(), name: "Same Meta With Secret", kind: .genericWebhook, isEnabled: true
    )
    let live = LiveSettingsSnapshot(
      serverProfiles: [
        ServerProfile(
          id: UUID(),
          name: "Existing",
          host: "127.0.0.1",
          port: 9091,
          rpcPath: "/transmission/rpc",
          useHTTPS: false,
          username: "",
          password: ""
        )
      ],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: PushNotificationSettings(
        isEnabled: true,
        channels: [channelSecretMatch],
        cooldownMinutes: 15
      ),
      generalPreferences: BackupGeneralPreferences(),
      pushChannelIDsWithSecrets: [channelSecretMatch.id]
    )
    // Intentionally omit channelChanged from payload.credentialsRequiringReentry while keeping
    // channelSecretMatch in channelIDsRequiringSecrets to verify both appear in preview.
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(
        isEnabled: true,
        channels: [channelChanged, channelSecretMatch],
        cooldownMinutes: 5,
        channelIDsRequiringSecrets: [channelSecretMatch.id]
      ),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .pushChannelSecret,
          targetID: channelSecretMatch.id,
          displayName: channelSecretMatch.name
        )
      ]
    )
    let tempDir = try makeTempDir("push-acl-replace")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let storage = SettingsBackupStorage(directoryURL: tempDir.appendingPathComponent("backups"))
    _ = try storage.writeAndVerifyGeneration(
      payload: payload, password: "PushPassword#2", iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(storage.activeArchiveURL())
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "PushPassword#2", liveSnapshot: live
    )
    let keepLocalItems = SettingsRestoreSheet.previewCredentialsRequiringReentry(
      in: preview, conflictChoices: ["pushNotifications": .keepLocal]
    )
    #expect(keepLocalItems.isEmpty)

    let useBackupItems = SettingsRestoreSheet.previewCredentialsRequiringReentry(
      in: preview, conflictChoices: ["pushNotifications": .useBackup]
    )
    #expect(
      Set(useBackupItems.filter { $0.kind == .pushChannelSecret }.map(\.targetID))
        == [channelChanged.id, channelSecretMatch.id]
    )

    // Held channels must route fresh-secret saves through replaceSecret (allowACLReset: true).
    #expect(
      PushChannelEditorSheet.shouldReplaceSecrets(
        didFailLoadingSecrets: false,
        isHeldAfterRestore: true,
        hasCredentialFailure: false,
        hasDestinationSummaryError: false
      ))
    #expect(
      PushChannelEditorSheet.shouldReplaceSecrets(
        didFailLoadingSecrets: false,
        isHeldAfterRestore: false,
        hasCredentialFailure: true,
        hasDestinationSummaryError: false
      ))
    #expect(
      PushChannelEditorSheet.shouldReplaceSecrets(
        didFailLoadingSecrets: false,
        isHeldAfterRestore: false,
        hasCredentialFailure: false,
        hasDestinationSummaryError: true
      ))
    #expect(
      !PushChannelEditorSheet.shouldReplaceSecrets(
        didFailLoadingSecrets: false,
        isHeldAfterRestore: false,
        hasCredentialFailure: false,
        hasDestinationSummaryError: false
      ))

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-push-acl-replace")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let aclStore = ACLDeniedSavePushSecretStore()
    aclStore.seed(
      "{\"webhookURL\":\"https://old.example/hook\"}", forKey: channelChanged.id.uuidString,
      denySave: true)
    let appState = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      notificationDeliverer: CountingNotificationDeliverer(),
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: aclStore
    )
    appState.pushNotificationSettings = PushNotificationSettings(
      isEnabled: true, channels: [channelChanged]
    )
    appState.restoreSafetyHold = RestoreSafetyHoldState(
      heldPushChannelIDs: [channelChanged.id],
      holdOutgoingNotifications: false,
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .pushChannelSecret, targetID: channelChanged.id, displayName: channelChanged.name
        )
      ]
    )
    appState.restoreSafetyHold.save(to: defaults)

    let freshSecrets = PushChannelSecrets(webhookURL: "https://fresh.example.invalid/hook")
    #expect(throws: KeychainCredentialStoreError.self) {
      try appState.savePushChannel(channelChanged, secrets: freshSecrets)
    }
    #expect(appState.restoreSafetyHold.isPushChannelHeld(channelChanged.id))

    try appState.replacePushChannel(channelChanged, secrets: freshSecrets)
    #expect(aclStore.replaceCallCount == 1)
    #expect(!appState.restoreSafetyHold.isPushChannelHeld(channelChanged.id))
    #expect(
      !appState.restoreSafetyHold.credentialsRequiringReentry.contains {
        $0.kind == .pushChannelSecret && $0.targetID == channelChanged.id
      }
    )
  }

  @Test("Zero-profile onboarding restore stays offline through dismiss and relaunch")
  func zeroProfileOnboardingRestoreStaysOffline() async throws {
    let tempDir = try makeTempDir("zero-profile-onboarding")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Create a valid settings-only backup (no saved server profile, as after Skip Setup).
    let (sourceDefaults, sourceSuite) = try TestUserDefaults.makeIsolated(
      scope: "backup-zero-src"
    )
    defer { TestUserDefaults.cleanup(defaults: sourceDefaults, suiteName: sourceSuite) }
    let sourceStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("src-backups", isDirectory: true)
    )
    let sourceState = AppState(
      transport: CountingRPCTransport(),
      userDefaults: sourceDefaults,
      autoStartPolling: false,
      notificationDeliverer: CountingNotificationDeliverer(),
      rssFileURL: tempDir.appendingPathComponent("src-rss.json"),
      backupStorage: sourceStorage
    )
    sourceState.dismissOnboarding()
    sourceState.pollingInterval = 5
    _ = try await sourceState.createSettingsBackup(
      password: "EmptyProfile#1",
      iterations: Self.testIterations
    ).get()
    let archiveURL = try #require(sourceStorage.activeArchiveURL())

    // Clean destination with no saved server profile.
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-zero-dst")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("dst-backups", isDirectory: true)
    )
    let rssFileURL = tempDir.appendingPathComponent("dst-rss.json")
    let creds = InMemoryCredentialStore()
    let rpc = HostRoutingRPCTransport()

    func makeDestinationState(autoStartPolling: Bool) -> AppState {
      AppState(
        transport: rpc,
        userDefaults: defaults,
        autoStartPolling: autoStartPolling,
        deferInteractiveStartup: true,
        notificationDeliverer: CountingNotificationDeliverer(),
        dockTileUpdater: NoopDockTileUpdater(),
        credentialStore: creds,
        rssFileURL: rssFileURL,
        pushSecretStore: InMemoryCredentialStore(),
        launchAtLoginService: NoopLaunchAtLoginService(),
        appearanceApplier: NoopAppearanceApplier(),
        languageApplier: NoopLanguageApplier(),
        inAppUpdater: BackupTestUpdater(),
        clipboardWriter: NoopClipboardWriter(),
        externalURLOpener: NoopExternalURLOpener(),
        transferHistoryStore: InMemoryTransferHistoryStore(),
        widgetSnapshotStore: WidgetSnapshotStore(
          fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
        ),
        widgetCenterReloader: NoopWidgetCenterReloader(),
        backupStorage: backupStorage
      )
    }

    let appState = makeDestinationState(autoStartPolling: false)
    appState.isOnboardingPresented = true
    let preview = try await appState.previewSettingsRestore(
      at: archiveURL, password: "EmptyProfile#1"
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      choices[item.id] = .useBackup
    }
    let commitResult = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: [],
      fromOnboarding: true
    ).get()

    #expect(commitResult.profileCount == 0)
    #expect(!appState.hasCompletedOnboarding)
    #expect(defaults.object(forKey: AppState.Keys.hasCompletedOnboarding) as? Bool == false)
    #expect(appState.isOnboardingPresented)
    #expect(AppState.shouldPresentOnboardingOnLaunch(userDefaults: defaults))
    #expect(appState.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))
    #expect(await rpc.totalRequests(for: "127.0.0.1") == 0)

    // Relaunch before dismissing onboarding: setup stays pending and auto-probe is blocked.
    let pendingRelaunch = makeDestinationState(autoStartPolling: true)
    defer { pendingRelaunch.stopPolling() }
    #expect(!pendingRelaunch.hasCompletedOnboarding)
    #expect(AppState.shouldPresentOnboardingOnLaunch(userDefaults: defaults))
    #expect(pendingRelaunch.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))
    #expect(
      !OnboardingWizardPolicy.shouldAutoProbeLocalDaemonOnAppear(
        isLocalMode: true,
        initialProfileID: ServerProfile.defaultLocal.id,
        currentSelectedProfileID: pendingRelaunch.selectedProfileID,
        localDaemonStatus: .running(binaryPath: "/usr/local/bin/transmission-daemon"),
        restoreSafetyHold: pendingRelaunch.restoreSafetyHold
      )
    )
    #expect(
      OnboardingWizardPolicy.shouldAutoProbeLocalDaemonOnAppear(
        isLocalMode: true,
        initialProfileID: ServerProfile.defaultLocal.id,
        currentSelectedProfileID: ServerProfile.defaultLocal.id,
        localDaemonStatus: .running(binaryPath: "/usr/local/bin/transmission-daemon"),
        restoreSafetyHold: .inactive
      )
    )
    #expect(
      !OnboardingWizardPolicy.shouldAutoProbeLocalDaemonOnAppear(
        isLocalMode: false,
        initialProfileID: ServerProfile.defaultLocal.id,
        currentSelectedProfileID: ServerProfile.defaultLocal.id,
        localDaemonStatus: .running(binaryPath: "/usr/local/bin/transmission-daemon"),
        restoreSafetyHold: .inactive
      )
    )
    #expect(
      !OnboardingWizardPolicy.shouldAutoProbeLocalDaemonOnAppear(
        isLocalMode: true,
        initialProfileID: ServerProfile.defaultLocal.id,
        currentSelectedProfileID: UUID(),
        localDaemonStatus: .running(binaryPath: "/usr/local/bin/transmission-daemon"),
        restoreSafetyHold: .inactive
      )
    )
    pendingRelaunch.stopPolling()
    #expect(await rpc.totalRequests(for: "127.0.0.1") == 0)

    // Invoke the exact ContentView onboarding sheet onDismiss callback.
    appState.dismissOnboarding()
    appState.handleModalSheetDismissed()
    await Task.yield()
    if case .disconnected = appState.connectionState {
      // Expected paused state.
    } else {
      Issue.record("Expected disconnected state after dismissing held onboarding")
    }
    #expect(appState.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))
    #expect(await rpc.totalRequests(for: "127.0.0.1") == 0)

    // Relaunch with the empty saved profile list; fallback must remain held.
    let relaunched = makeDestinationState(autoStartPolling: true)
    defer { relaunched.stopPolling() }
    #expect(relaunched.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))
    relaunched.startPolling(initialManualRefresh: true)
    await Task.yield()
    #expect(await rpc.totalRequests(for: "127.0.0.1") == 0)

    // Explicit approval releases the hold and resumes polling.
    relaunched.releaseRestoredConnectionsHold()
    try await rpc.waitForTorrentGets(host: "127.0.0.1", atLeast: 2)
    #expect(relaunched.connectionState.isConnected)
    relaunched.stopPolling()

    // Explicit onboarding configuration approves Local Mac, while corrupt hold fails closed.
    let (configDefaults, configSuite) = try TestUserDefaults.makeIsolated(
      scope: "backup-zero-config"
    )
    defer { TestUserDefaults.cleanup(defaults: configDefaults, suiteName: configSuite) }
    let configRPC = HostRoutingRPCTransport()
    let configState = AppState(
      transport: configRPC,
      userDefaults: configDefaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("cfg-rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("cfg-widget.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      backupStorage: SettingsBackupStorage(
        directoryURL: tempDir.appendingPathComponent("cfg-backups", isDirectory: true)
      )
    )
    defer { configState.stopPolling() }
    configState.isOnboardingPresented = true
    let cfgPreview = try await configState.previewSettingsRestore(
      at: archiveURL, password: "EmptyProfile#1"
    ).get()
    var cfgChoices: [String: RestoreConflictChoice] = [:]
    for item in cfgPreview.diffItems where item.status == .conflicting {
      cfgChoices[item.id] = .useBackup
    }
    _ = try await configState.commitSettingsRestore(
      preview: cfgPreview,
      conflictChoices: cfgChoices,
      acknowledgedWeakeningIDs: [],
      fromOnboarding: true
    ).get()
    #expect(configState.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))

    // Corrupt safety hold must fail closed in applyOnboardingStep2 with zero RPCs.
    let savedValidHold = configState.restoreSafetyHold
    configState.restoreSafetyHold = RestoreSafetyHoldState(
      holdWatchFolder: true,
      holdOutgoingNotifications: true,
      holdAllAfterCorruptState: true
    )
    let corruptCompleted = await configState.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: nil, launchAtLogin: false
    )
    #expect(!corruptCompleted)
    #expect(await configRPC.totalRequests(for: "127.0.0.1") == 0)

    configState.restoreSafetyHold = savedValidHold
    configState.restoreSafetyHold.save(to: configDefaults)
    configState.applyOnboardingServerProfile(ServerProfile.defaultLocal, isRemote: false)
    let completed = await configState.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(completed)
    #expect(!configState.restoreSafetyHold.isProfileHeld(ServerProfile.defaultLocal.id))
    #expect(configState.hasCompletedOnboarding)
    try await configRPC.waitForTorrentGets(host: "127.0.0.1", atLeast: 1)
  }

  @Test("Zero-profile restore preserves normal polling for existing reviewed local server")
  func zeroProfileRestorePreservesExistingLocalServer() async throws {
    let tempDir = try makeTempDir("zero-profile-existing-local")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (sourceDefaults, sourceSuite) = try TestUserDefaults.makeIsolated(
      scope: "backup-zero-existing-src"
    )
    defer { TestUserDefaults.cleanup(defaults: sourceDefaults, suiteName: sourceSuite) }
    let sourceStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("src-backups", isDirectory: true)
    )
    let sourceState = AppState(
      transport: CountingRPCTransport(),
      userDefaults: sourceDefaults,
      autoStartPolling: false,
      notificationDeliverer: CountingNotificationDeliverer(),
      rssFileURL: tempDir.appendingPathComponent("src-rss.json"),
      backupStorage: sourceStorage
    )
    sourceState.pollingInterval = 5
    _ = try await sourceState.createSettingsBackup(
      password: "EmptyProfile#2",
      iterations: Self.testIterations
    ).get()
    let archiveURL = try #require(sourceStorage.activeArchiveURL())

    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "backup-zero-existing-dst")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let reviewedLocal = ServerProfile.defaultLocal
    try store.saveProfiles([reviewedLocal])
    store.setSelectedProfileID(reviewedLocal.id)
    defaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)

    let rpc = HostRoutingRPCTransport()
    let appState = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: true,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      dockTileUpdater: NoopDockTileUpdater(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("dst-rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget-snapshot.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader(),
      backupStorage: SettingsBackupStorage(
        directoryURL: tempDir.appendingPathComponent("dst-backups", isDirectory: true)
      )
    )
    defer { appState.stopPolling() }

    let preview = try await appState.previewSettingsRestore(
      at: archiveURL, password: "EmptyProfile#2"
    ).get()
    var choices: [String: RestoreConflictChoice] = [:]
    for item in preview.diffItems where item.status == .conflicting {
      choices[item.id] = .useBackup
    }
    _ = try await appState.commitSettingsRestore(
      preview: preview,
      conflictChoices: choices,
      acknowledgedWeakeningIDs: []
    ).get()

    #expect(!appState.restoreSafetyHold.isProfileHeld(reviewedLocal.id))
    appState.startPolling(initialManualRefresh: true)
    try await rpc.waitForTorrentGets(host: "127.0.0.1", atLeast: 2)
    #expect(appState.connectionState.isConnected)
  }

  private actor AlwaysFailingRPCTransport: RPCTransport {
    private var requestCount = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      requestCount += 1
      let url = request.url ?? URL(fileURLWithPath: "/")
      let response =
        HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)
        ?? URLResponse()
      return (Data("Unauthorized".utf8), response)
    }

    func count() -> Int { requestCount }
  }

  @Test("applyOnboardingStep2 keeps hold for credential re-entry and failed connection checks")
  func applyOnboardingStep2PreservesRestoreHoldOnReentryAndFailure() async throws {
    let tempDir = try makeTempDir("onboarding-step2-hold")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "onboarding-step2-hold")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let restoredProfile = ServerProfile.defaultLocal
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([restoredProfile])
    store.setSelectedProfileID(restoredProfile.id)
    defaults.set(false, forKey: AppState.Keys.hasCompletedOnboarding)

    let failingRPC = AlwaysFailingRPCTransport()
    let state = AppState(
      transport: failingRPC,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener()
    )
    defer { state.stopPolling() }

    // Pending .serverPassword re-entry must block Step 2 with zero RPCs and preserve hold.
    state.restoreSafetyHold = RestoreSafetyHoldState(
      heldProfileIDs: [restoredProfile.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword,
          targetID: restoredProfile.id,
          displayName: restoredProfile.name
        )
      ]
    )
    state.restoreSafetyHold.save(to: defaults)
    let blockedReentry = await state.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(!blockedReentry)
    #expect(await failingRPC.count() == 0)
    #expect(state.restoreSafetyHold.isProfileHeld(restoredProfile.id))
    #expect(RestoreSafetyHoldState.load(from: defaults).isProfileHeld(restoredProfile.id))

    // Failed connection check without credential re-entry must also keep the hold persisted.
    state.restoreSafetyHold = RestoreSafetyHoldState(heldProfileIDs: [restoredProfile.id])
    state.restoreSafetyHold.save(to: defaults)
    let failedResult = await state.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(!failedResult)
    #expect(state.restoreSafetyHold.isProfileHeld(restoredProfile.id))
    #expect(RestoreSafetyHoldState.load(from: defaults).isProfileHeld(restoredProfile.id))
    #expect(!state.hasCompletedOnboarding)
  }

  @Test("Onboarding Step 1 password save clears only that server reentry and resumes after Step 2")
  func onboardingStep1ClearsOnlyVerifiedServerReentryAndResumesAfterStep2() async throws {
    let tempDir = try makeTempDir("onboarding-reentry-two-servers")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "onboarding-reentry-two-servers"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "alpha.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "beta.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "bob",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([serverA, serverB])
    store.setSelectedProfileID(serverA.id)
    defaults.set(false, forKey: AppState.Keys.hasCompletedOnboarding)

    let initialHold = RestoreSafetyHoldState(
      heldProfileIDs: [serverA.id, serverB.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverA.id, displayName: serverA.name
        ),
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverB.id, displayName: serverB.name
        ),
        CredentialReentryItem(
          kind: .pushChannelSecret, targetID: serverA.id, displayName: "Shared ID Push"
        ),
      ]
    )
    initialHold.save(to: defaults)

    func makeState(transport: any RPCTransport) -> AppState {
      AppState(
        transport: transport,
        userDefaults: defaults,
        autoStartPolling: false,
        deferInteractiveStartup: true,
        notificationDeliverer: CountingNotificationDeliverer(),
        credentialStore: creds,
        rssFileURL: tempDir.appendingPathComponent("rss.json"),
        pushSecretStore: InMemoryCredentialStore(),
        launchAtLoginService: NoopLaunchAtLoginService(),
        appearanceApplier: NoopAppearanceApplier(),
        languageApplier: NoopLanguageApplier(),
        inAppUpdater: BackupTestUpdater(),
        clipboardWriter: NoopClipboardWriter(),
        externalURLOpener: NoopExternalURLOpener(),
        transferHistoryStore: InMemoryTransferHistoryStore(),
        widgetSnapshotStore: WidgetSnapshotStore(
          fileURL: tempDir.appendingPathComponent("widget.json")
        ),
        widgetCenterReloader: NoopWidgetCenterReloader()
      )
    }

    let firstRPC = HostRoutingRPCTransport()
    let firstState = makeState(transport: firstRPC)
    defer { firstState.stopPolling() }

    // Failed Step 1 save must keep both servers' holds and re-entry records persisted.
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    creds.setForcedSaveError(denied)
    var draftA = serverA
    draftA.password = "pw-alpha"
    #expect(firstState.applyOnboardingServerProfile(draftA, isRemote: true).isFailure)
    #expect(firstState.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(firstState.hasPendingServerCredentialReentry(for: serverB.id))
    #expect(firstState.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(firstState.restoreSafetyHold.isProfileHeld(serverB.id))
    let persistedAfterFail = RestoreSafetyHoldState.load(from: defaults)
    #expect(
      persistedAfterFail.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverA.id
      }
    )
    #expect(
      !(await firstState.applyOnboardingStep2(
        ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
      ))
    )
    #expect(await firstRPC.totalRequests(for: "alpha.example") == 0)
    #expect(await firstRPC.totalRequests(for: "beta.example") == 0)

    // Relaunching after the failed save leaves Server A empty, held, and still blocked.
    let afterFailedRelaunchRPC = HostRoutingRPCTransport()
    let afterFailedRelaunch = makeState(transport: afterFailedRelaunchRPC)
    defer { afterFailedRelaunch.stopPolling() }
    #expect(afterFailedRelaunch.selectedProfile.password.isEmpty)
    #expect(afterFailedRelaunch.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(afterFailedRelaunch.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(
      !(await afterFailedRelaunch.applyOnboardingStep2(
        ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
      ))
    )
    #expect(await afterFailedRelaunchRPC.totalRequests(for: "alpha.example") == 0)

    // Saving an empty password must not clear the pending re-entry record.
    creds.setForcedSaveError(nil)
    var emptyDraftA = serverA
    emptyDraftA.password = ""
    #expect(afterFailedRelaunch.applyOnboardingServerProfile(emptyDraftA, isRemote: true) == .saved)
    #expect(afterFailedRelaunch.hasPendingServerCredentialReentry(for: serverA.id))

    // A transient failure followed by retrying the exact same password clears only Server A.
    creds.setForcedSaveError(denied)
    draftA.password = "pw-alpha-working"
    #expect(afterFailedRelaunch.applyOnboardingServerProfile(draftA, isRemote: true).isFailure)
    #expect(afterFailedRelaunch.hasPendingServerCredentialReentry(for: serverA.id))

    creds.setForcedSaveError(nil)
    #expect(afterFailedRelaunch.applyOnboardingServerProfile(draftA, isRemote: true) == .saved)
    #expect(creds.snapshot()[serverA.id] == "pw-alpha-working")
    #expect(!afterFailedRelaunch.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(afterFailedRelaunch.hasPendingServerCredentialReentry(for: serverB.id))
    #expect(afterFailedRelaunch.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(afterFailedRelaunch.restoreSafetyHold.isProfileHeld(serverB.id))
    let persistedAfterSave = RestoreSafetyHoldState.load(from: defaults)
    #expect(
      !persistedAfterSave.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverA.id
      }
    )
    #expect(
      persistedAfterSave.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverB.id
      }
    )
    #expect(
      persistedAfterSave.credentialsRequiringReentry.contains {
        $0.kind == .pushChannelSecret && $0.targetID == serverA.id
      }
    )
    #expect(persistedAfterSave.isProfileHeld(serverA.id))
    #expect(await afterFailedRelaunchRPC.totalRequests(for: "alpha.example") == 0)
    #expect(await afterFailedRelaunchRPC.totalRequests(for: "beta.example") == 0)

    // Relaunch after Step 1 save before Step 2 approval preserves the hold without re-entry block.
    let beforeApprovalRPC = HostRoutingRPCTransport()
    let beforeApproval = makeState(transport: beforeApprovalRPC)
    defer { beforeApproval.stopPolling() }
    #expect(beforeApproval.selectedProfile.password == "pw-alpha-working")
    #expect(!beforeApproval.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(beforeApproval.hasPendingServerCredentialReentry(for: serverB.id))
    #expect(beforeApproval.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(beforeApproval.restoreSafetyHold.isProfileHeld(serverB.id))
    #expect(await beforeApprovalRPC.totalRequests(for: "alpha.example") == 0)
    #expect(await beforeApprovalRPC.totalRequests(for: "beta.example") == 0)

    // Step 2 verifies and resumes Server A only; Server B stays held and blocked.
    let approved = await beforeApproval.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(approved)
    #expect(!beforeApproval.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(beforeApproval.restoreSafetyHold.isProfileHeld(serverB.id))
    #expect(beforeApproval.hasPendingServerCredentialReentry(for: serverB.id))
    let persistedAfterApproval = RestoreSafetyHoldState.load(from: defaults)
    #expect(!persistedAfterApproval.isProfileHeld(serverA.id))
    #expect(persistedAfterApproval.isProfileHeld(serverB.id))
    #expect(
      persistedAfterApproval.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverB.id
      }
    )
    try await beforeApprovalRPC.waitForTorrentGets(host: "alpha.example", atLeast: 1)
    #expect(await beforeApprovalRPC.totalRequests(for: "beta.example") == 0)

    beforeApproval.selectProfile(serverB.id)
    #expect(beforeApproval.restoreSafetyHold.isProfileHeld(serverB.id))
    #expect(await beforeApprovalRPC.totalRequests(for: "beta.example") == 0)
  }

  @Test("Metadata edits preserve reentry while explicit replacement and retry clear only reentry")
  func metadataEditsPreserveReentryAndReplacementClearsIt() throws {
    let tempDir = try makeTempDir("server-reentry-metadata-replace")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "server-reentry-metadata-replace"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "alpha.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "existing-local-password",
      downloadDirPresets: ["/downloads"]
    )
    let serverB = ServerProfile(
      id: UUID(),
      name: "Server B",
      host: "beta.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "bob",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let creds = InMemoryCredentialStore(
      initialPasswords: [serverA.id: "existing-local-password"]
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([serverA, serverB])
    store.setSelectedProfileID(serverA.id)

    let hold = RestoreSafetyHoldState(
      heldProfileIDs: [serverA.id, serverB.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverA.id, displayName: serverA.name
        ),
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverB.id, displayName: serverB.name
        ),
      ]
    )
    hold.save(to: defaults)

    let state = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore()
    )
    defer { state.stopPolling() }

    // Metadata-only edit (fleet monitoring toggle) must not clear pending password re-entry.
    state.setFleetMonitoringEnabled(true, for: serverA.id)
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // Failed explicit replacement must preserve re-entry and hold.
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    creds.setForcedSaveError(denied)
    #expect(state.replaceServerPassword("replacement-a", for: serverA.id).isFailure)
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // Successful explicit replacement clears only Server A's re-entry and keeps its hold.
    creds.setForcedSaveError(nil)
    #expect(state.replaceServerPassword("existing-local-password", for: serverA.id) == .saved)
    #expect(!state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(state.hasPendingServerCredentialReentry(for: serverB.id))

    // Failed Step 1 replacement followed by retryPendingCredentialSaves clears Server B's reentry.
    state.selectProfile(serverB.id)
    creds.setForcedSaveError(denied)
    var draftB = serverB
    draftB.password = "replacement-b"
    guard case .failed = state.applyOnboardingServerProfile(draftB, isRemote: true) else {
      Issue.record(
        "Expected retryable .failed status when saving replacement password for Server B")
      return
    }
    #expect(state.hasPendingServerCredentialReentry(for: serverB.id))
    creds.setForcedSaveError(nil)
    #expect(state.retryPendingCredentialSaves())
    #expect(!state.hasPendingServerCredentialReentry(for: serverB.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverB.id))
    #expect(
      !RestoreSafetyHoldState.load(from: defaults).credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverB.id
      }
    )
  }

  @Test("Confirming same password after Keychain retry clears reentry and holds until Step 2")
  func confirmingSamePasswordAfterRetryClearsReentryAndHoldsUntilStep2() async throws {
    let tempDir = try makeTempDir("server-reentry-same-password")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "server-reentry-same-password"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "same.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let creds = InMemoryCredentialStore(
      initialPasswords: [serverA.id: "working-same-pw"],
      forcedLoadErrorsByProfileID: [serverA.id: denied]
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([serverA])
    store.setSelectedProfileID(serverA.id)
    defaults.set(false, forKey: AppState.Keys.hasCompletedOnboarding)
    RestoreSafetyHoldState(
      heldProfileIDs: [serverA.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverA.id, displayName: serverA.name
        )
      ]
    ).save(to: defaults)

    let rpc = HostRoutingRPCTransport()
    let state = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader()
    )
    defer { state.stopPolling() }

    // Loading the existing password clears the Keychain error, not the restore re-entry record.
    creds.setForcedLoadError(nil, for: serverA.id)
    #expect(state.retryServerCredentialAccess(for: serverA.id))
    #expect(state.selectedProfile.password == "working-same-pw")
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // Untouched save with the same prefilled password does not bypass re-entry.
    var draftA = state.selectedProfile
    #expect(state.applyOnboardingServerProfile(draftA, isRemote: true) == .saved)
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))

    // Explicit re-entry of the same password clears re-entry on .saved after any retryable fail.
    creds.setForcedSaveError(denied)
    draftA.password = "working-same-pw"
    guard
      case .failed = state.applyOnboardingServerProfile(
        draftA, isRemote: true, confirmRestoredPasswordReentry: true
      )
    else {
      Issue.record("Expected retryable .failed status when confirming same password")
      return
    }
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    creds.setForcedSaveError(nil)
    #expect(
      state.applyOnboardingServerProfile(
        draftA, isRemote: true, confirmRestoredPasswordReentry: true
      ) == .saved
    )
    #expect(!state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(await rpc.totalRequests(for: "same.example") == 0)

    let approved = await state.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(approved)
    #expect(!state.restoreSafetyHold.isProfileHeld(serverA.id))
    try await rpc.waitForTorrentGets(host: "same.example", atLeast: 1)
  }

  @Test("Settings draft recognizes explicit same-password reentry after Keychain retry")
  func settingsDraftRecognizesExplicitSamePasswordReentryAfterRetry() async throws {
    let tempDir = try makeTempDir("settings-reentry-same-password")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "settings-reentry-same-password"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverA = ServerProfile(
      id: UUID(),
      name: "Server A",
      host: "settings-same.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let creds = InMemoryCredentialStore(
      initialPasswords: [serverA.id: "working-same-pw"],
      forcedLoadErrorsByProfileID: [serverA.id: denied]
    )
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([serverA])
    store.setSelectedProfileID(serverA.id)
    defaults.set(false, forKey: AppState.Keys.hasCompletedOnboarding)
    RestoreSafetyHoldState(
      heldProfileIDs: [serverA.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverA.id, displayName: serverA.name
        )
      ]
    ).save(to: defaults)

    let rpc = HostRoutingRPCTransport()
    let state = AppState(
      transport: rpc,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      inAppUpdater: BackupTestUpdater(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      transferHistoryStore: InMemoryTransferHistoryStore(),
      widgetSnapshotStore: WidgetSnapshotStore(
        fileURL: tempDir.appendingPathComponent("widget.json")
      ),
      widgetCenterReloader: NoopWidgetCenterReloader()
    )
    defer { state.stopPolling() }

    // Retry loads the existing password while keeping the restore re-entry requirement.
    creds.setForcedLoadError(nil, for: serverA.id)
    #expect(state.retryServerCredentialAccess(for: serverA.id))
    let loaded = state.selectedProfile
    var passwordDraft = ServerProfilePasswordDraftState()
    passwordDraft.load(password: "")
    passwordDraft.applyRecoveredPassword(loaded.password)
    #expect(passwordDraft.originalPassword == "working-same-pw")
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // 1. Untouched prefill keeps Save disabled and never confirms re-entry.
    var draft = loaded
    let untouchedConfirms = passwordDraft.confirmsRestoredPasswordReentry(
      draftPassword: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(!untouchedConfirms)
    #expect(
      !ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: draft,
        saved: loaded,
        portText: "\(draft.port)",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: state.hasPendingCredentialSave(for: serverA.id),
        didRequestClearStoredPassword: passwordDraft.didRequestClearStoredPassword,
        hasPendingRestoredPasswordConfirmation: untouchedConfirms
      )
    )

    // 2. Metadata-only change (rename) enables Save but still passes false for confirmation.
    draft.name = "Renamed Server A"
    let renameConfirms = passwordDraft.confirmsRestoredPasswordReentry(
      draftPassword: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(!renameConfirms)
    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: draft,
        saved: loaded,
        portText: "\(draft.port)",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: state.hasPendingCredentialSave(for: serverA.id),
        didRequestClearStoredPassword: passwordDraft.didRequestClearStoredPassword,
        hasPendingRestoredPasswordConfirmation: renameConfirms
      )
    )
    let renameStatus = state.updateProfile(draft, confirmRestoredPasswordReentry: renameConfirms)
    #expect(renameStatus == .saved)
    passwordDraft.recordSaveResult(renameStatus, installedPassword: draft.password)
    #expect(state.selectedProfile.name == "Renamed Server A")
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // 3. Clearing and retyping the same valid password enables Save even with draft == saved.
    let savedAfterRename = state.selectedProfile
    draft = savedAfterRename
    draft.password = ""
    passwordDraft.recordEdit(
      newValue: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(
      !passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: draft.password,
        hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
      )
    )
    draft.password = "working-same-pw"
    passwordDraft.recordEdit(
      newValue: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(draft == savedAfterRename)
    let reentryEdited = passwordDraft.hasPasswordEdit(draftPassword: draft.password)
    let reentryConfirms = passwordDraft.confirmsRestoredPasswordReentry(
      draftPassword: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(reentryEdited)
    #expect(reentryConfirms)
    #expect(
      ServerProfileDraftPolicy.hasUnsavedChanges(
        draft: draft,
        saved: savedAfterRename,
        portText: "\(draft.port)",
        pendingPresetPath: "",
        pendingRemotePrefix: "",
        pendingLocalMountPrefix: "",
        hasPendingCredentialSave: state.hasPendingCredentialSave(for: serverA.id),
        didRequestClearStoredPassword: passwordDraft.didRequestClearStoredPassword,
        hasPendingRestoredPasswordConfirmation: reentryConfirms
      )
    )

    // Explicit same-value re-entry is preserved if saved.password changes concurrently.
    var concurrentlyUpdated = savedAfterRename
    concurrentlyUpdated.password = "other-concurrent-pw"
    let merged = ServerProfileDraftPolicy.syncExternalPaths(
      into: draft,
      from: concurrentlyUpdated,
      originalPassword: passwordDraft.originalPassword,
      clearRequested: passwordDraft.didRequestClearStoredPassword,
      passwordEdited: reentryEdited
    )
    #expect(merged.password == "working-same-pw")

    // 4. Failed Keychain save keeps confirmation state, re-entry requirement, and server hold.
    creds.setForcedSaveError(denied)
    let failedStatus = state.updateProfile(
      draft, confirmRestoredPasswordReentry: reentryConfirms
    )
    guard case .failed = failedStatus else {
      Issue.record("Expected retryable .failed status when confirming same password")
      return
    }
    let installedAfterFailure = state.selectedProfile == draft ? draft.password : nil
    passwordDraft.recordSaveResult(failedStatus, installedPassword: installedAfterFailure)
    #expect(passwordDraft.didConfirmPendingReentryEdit)
    #expect(state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))

    // 5. Retrying after Keychain recovers clears re-entry but keeps server approval separate.
    creds.setForcedSaveError(nil)
    let retryConfirms = passwordDraft.confirmsRestoredPasswordReentry(
      draftPassword: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(retryConfirms)
    let savedStatus = state.updateProfile(draft, confirmRestoredPasswordReentry: retryConfirms)
    #expect(savedStatus == .saved)
    passwordDraft.recordSaveResult(savedStatus, installedPassword: draft.password)
    #expect(!passwordDraft.didConfirmPendingReentryEdit)
    #expect(!state.hasPendingServerCredentialReentry(for: serverA.id))
    #expect(state.restoreSafetyHold.isProfileHeld(serverA.id))
    #expect(await rpc.totalRequests(for: "settings-same.example") == 0)

    // After re-entry clears, same-value edits do not set pending confirmation or block adoption.
    passwordDraft.recordEdit(
      newValue: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
    )
    #expect(!passwordDraft.didConfirmPendingReentryEdit)
    #expect(
      !passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: draft.password,
        hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: serverA.id)
      )
    )
    #expect(
      ServerProfileDraftPolicy.syncExternalPaths(
        into: draft,
        from: concurrentlyUpdated,
        originalPassword: passwordDraft.originalPassword,
        clearRequested: passwordDraft.didRequestClearStoredPassword,
        passwordEdited: passwordDraft.hasPasswordEdit(draftPassword: draft.password)
      ).password == "other-concurrent-pw"
    )

    // Server approval remains a separate step.
    let approved = await state.applyOnboardingStep2(
      ptSafeMode: true, downloadDir: "/downloads", launchAtLogin: false
    )
    #expect(approved)
    #expect(!state.restoreSafetyHold.isProfileHeld(serverA.id))
    try await rpc.waitForTorrentGets(host: "settings-same.example", atLeast: 1)
  }

  @Test("Background retry clearing pending reentry resets draft flag so external rotation wins")
  func backgroundRetryClearingReentryAllowsExternalPasswordRotation() async throws {
    let tempDir = try makeTempDir("settings-reentry-bg-retry")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "settings-reentry-bg-retry"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let server = ServerProfile(
      id: UUID(),
      name: "NAS",
      host: "bg-retry.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "",
      downloadDirPresets: ["/downloads"]
    )
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    let creds = InMemoryCredentialStore(initialPasswords: [server.id: "old-pw"])
    creds.setForcedSaveError(denied)
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([server])
    store.setSelectedProfileID(server.id)
    RestoreSafetyHoldState(
      heldProfileIDs: [server.id],
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: server.id, displayName: server.name
        )
      ]
    ).save(to: defaults)

    let state = AppState(
      transport: HostRoutingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore()
    )
    defer { state.stopPolling() }

    var passwordDraft = ServerProfilePasswordDraftState()
    passwordDraft.load(password: state.selectedProfile.password)
    var draft = state.selectedProfile
    draft.password = "old-pw"
    passwordDraft.recordEdit(
      newValue: draft.password,
      hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: server.id)
    )
    let failedStatus = state.updateProfile(
      draft,
      confirmRestoredPasswordReentry: passwordDraft.confirmsRestoredPasswordReentry(
        draftPassword: draft.password,
        hasPendingRestoredPasswordReentry: state.hasPendingServerCredentialReentry(for: server.id)
      )
    )
    guard case .failed = failedStatus else {
      Issue.record("Expected retryable .failed status")
      return
    }
    passwordDraft.recordSaveResult(failedStatus, installedPassword: draft.password)
    #expect(passwordDraft.didConfirmPendingReentryEdit)
    #expect(state.hasPendingServerCredentialReentry(for: server.id))

    // Background retry via updateProfilePaths clears re-entry (true -> false).
    creds.setForcedSaveError(nil)
    state.updateProfilePaths(
      id: server.id,
      downloadDirPresets: ["/downloads", "/movies"],
      remotePathMappings: []
    )
    #expect(!state.hasPendingServerCredentialReentry(for: server.id))
    passwordDraft.handlePendingReentryChange()
    #expect(!passwordDraft.didConfirmPendingReentryEdit)

    // A subsequent external password rotation must be adopted instead of reverted.
    #expect(state.replaceServerPassword("rotated-pw", for: server.id) == .saved)
    let merged = ServerProfileDraftPolicy.syncExternalPaths(
      into: draft,
      from: state.selectedProfile,
      originalPassword: passwordDraft.originalPassword,
      clearRequested: passwordDraft.didRequestClearStoredPassword,
      passwordEdited: passwordDraft.hasPasswordEdit(draftPassword: draft.password)
    )
    #expect(merged.password == "rotated-pw")
  }

  @Test("Pre-restore failed password save cannot clear post-restore reentry record")
  func preRestoreFailedPasswordSaveCannotClearPostRestoreReentry() async throws {
    let tempDir = try makeTempDir("prerestore-pending-reentry")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(
      scope: "prerestore-pending-reentry"
    )
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let serverID = UUID()
    let localServer = ServerProfile(
      id: serverID,
      name: "Local Name",
      host: "restore.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: "old-pw",
      downloadDirPresets: ["/downloads"]
    )
    let creds = InMemoryCredentialStore(initialPasswords: [serverID: "old-pw"])
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    try store.saveProfiles([localServer])
    store.setSelectedProfileID(serverID)

    let storage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups", isDirectory: true)
    )
    let state = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: creds,
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: InMemoryCredentialStore(),
      backupStorage: storage
    )
    defer { state.stopPolling() }

    // Create a pre-restore failed password save queued for retry on serverID.
    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    creds.setForcedSaveError(denied)
    var edited = localServer
    edited.password = "pending-pre-restore-pw"
    guard case .failed = state.updateProfile(edited) else {
      Issue.record("Expected retryable .failed status for pre-restore password save")
      return
    }
    #expect(state.hasPendingCredentialSave(for: serverID))

    // Restore a backup matching endpoint/username with changed name and hadStoredCredential=true.
    let backupProfile = BackupServerProfile(
      id: serverID,
      name: "Restored Name",
      host: "restore.example",
      port: 9091,
      rpcPath: "/transmission/rpc",
      rpcPathIsPercentEncoded: false,
      useHTTPS: true,
      username: "alice",
      downloadDirPresets: ["/downloads"],
      remotePathMappings: [],
      fleetMonitoringEnabled: false,
      engine: .transmission,
      hadStoredCredential: true
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [backupProfile],
      selectedProfileID: serverID,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(isEnabled: false, channels: []),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .serverPassword, targetID: serverID, displayName: "Restored Name"
        )
      ]
    )
    let archiveStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("archive-src", isDirectory: true)
    )
    _ = try archiveStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "RestorePass#488",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(archiveStorage.activeArchiveURL())
    let preview = try await state.previewSettingsRestore(
      at: archiveURL, password: "RestorePass#488"
    ).get()
    _ = try await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: ["profile:\(serverID.uuidString)": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    #expect(state.hasPendingServerCredentialReentry(for: serverID))
    #expect(state.restoreSafetyHold.isProfileHeld(serverID))
    #expect(!state.hasPendingCredentialSave(for: serverID))

    // Making Keychain writable and persisting/retrying must not clear the post-restore re-entry.
    creds.setForcedSaveError(nil)
    #expect(state.retryPendingCredentialSaves())
    state.persistProfiles()
    #expect(state.hasPendingServerCredentialReentry(for: serverID))
    #expect(state.restoreSafetyHold.isProfileHeld(serverID))
    #expect(
      RestoreSafetyHoldState.load(from: defaults).credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == serverID
      }
    )
    #expect(creds.snapshot()[serverID] == "old-pw")
  }

  private final class DeniedReadCredentialStore: CredentialStoring, PushSecretStoring,
    @unchecked Sendable
  {
    private let base = InMemoryCredentialStore()
    private let deniedProfileIDs: Set<UUID>
    private let deniedSecretKeys: Set<String>

    init(deniedProfileIDs: Set<UUID>, deniedSecretKeys: Set<String>) {
      self.deniedProfileIDs = deniedProfileIDs
      self.deniedSecretKeys = deniedSecretKeys
    }

    func loadPassword(for profileID: UUID) throws -> String? {
      if deniedProfileIDs.contains(profileID) {
        throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      }
      return try base.loadPassword(for: profileID)
    }

    func savePassword(_ password: String, for profileID: UUID) throws {
      try base.savePassword(password, for: profileID)
    }

    func deletePassword(for profileID: UUID) throws {
      try base.deletePassword(for: profileID)
    }

    func loadSecret(forKey key: String) throws -> String? {
      if deniedSecretKeys.contains(key) {
        throw KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
      }
      return try base.loadSecret(forKey: key)
    }

    func saveSecret(_ secret: String, forKey key: String) throws {
      try base.saveSecret(secret, forKey: key)
    }

    func deleteSecret(forKey key: String) throws {
      try base.deleteSecret(forKey: key)
    }
  }

  @Test("Denied Keychain entries survive AppState preview, Keep Both commit, and relaunch")
  func deniedKeychainEntriesSurviveAppStatePreviewCommitAndRelaunch() async throws {
    let tempDir = try makeTempDir("denied-keychain-appstate")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (srcDefaults, srcSuite) = try TestUserDefaults.makeIsolated(scope: "denied-kc-src")
    let (targetDefaults, targetSuite) = try TestUserDefaults.makeIsolated(scope: "denied-kc-target")
    defer {
      TestUserDefaults.cleanup(defaults: srcDefaults, suiteName: srcSuite)
      TestUserDefaults.cleanup(defaults: targetDefaults, suiteName: targetSuite)
    }

    let deniedServer = ServerProfile(
      id: UUID(),
      name: "Backup Denied",
      host: "denied.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: ""
    )
    let absentServer = ServerProfile(
      id: UUID(),
      name: "Backup Absent",
      host: "absent.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let deniedChannel = PushChannelConfig(
      id: UUID(),
      name: "Denied Push",
      kind: .genericWebhook,
      isEnabled: true
    )
    let absentChannel = PushChannelConfig(
      id: UUID(),
      name: "Absent Push",
      kind: .genericWebhook,
      isEnabled: true
    )

    let throwingCreds = DeniedReadCredentialStore(
      deniedProfileIDs: [deniedServer.id],
      deniedSecretKeys: [deniedChannel.id.uuidString]
    )
    let srcStore = PurePTStore(userDefaults: srcDefaults, credentialStore: throwingCreds)
    let srcRSS = RSSFeedStore(
      userDefaults: srcDefaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: throwingCreds,
      fileURL: tempDir.appendingPathComponent("src-rss.json")
    )
    try srcStore.saveProfiles([deniedServer, absentServer])
    srcStore.setSelectedProfileID(deniedServer.id)
    srcDefaults.set(
      try JSONEncoder().encode(
        PushNotificationSettings(
          isEnabled: true,
          channels: [deniedChannel, absentChannel],
          cooldownMinutes: 5
        )
      ),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )

    let (_, payload) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: srcStore,
      rssFeedStore: srcRSS,
      userDefaults: srcDefaults,
      pushSecretStore: throwingCreds,
      appVersion: "2.5.0"
    )
    let storage = SettingsBackupStorage(directoryURL: tempDir.appendingPathComponent("backups"))
    _ = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: "DeniedPass#459",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(storage.activeArchiveURL())

    // Configure target with conflicting server names and matching push channels
    // (different cooldown).
    let targetCreds = InMemoryCredentialStore()
    let targetStore = PurePTStore(userDefaults: targetDefaults, credentialStore: targetCreds)
    var localDenied = deniedServer
    localDenied.name = "Local Denied"
    var localAbsent = absentServer
    localAbsent.name = "Local Absent"
    try targetStore.saveProfiles([localDenied, localAbsent])
    targetStore.setSelectedProfileID(localDenied.id)
    targetDefaults.set(
      try JSONEncoder().encode(
        PushNotificationSettings(
          isEnabled: true,
          channels: [deniedChannel, absentChannel],
          cooldownMinutes: 15
        )
      ),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )
    targetDefaults.set(true, forKey: AppState.Keys.hasCompletedOnboarding)

    let targetState = AppState(
      transport: CountingRPCTransport(),
      userDefaults: targetDefaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: targetCreds,
      rssFileURL: tempDir.appendingPathComponent("target-rss.json"),
      pushSecretStore: targetCreds,
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      backupStorage: storage
    )
    defer { targetState.stopPolling() }

    let previewResult = await targetState.previewSettingsRestore(
      at: archiveURL, password: "DeniedPass#459"
    )
    guard case .success(let preview) = previewResult else {
      Issue.record("Expected preview success, got \(previewResult)")
      return
    }
    let choices: [String: RestoreConflictChoice] = [
      "profile:\(deniedServer.id.uuidString)": .keepBothRemapped,
      "profile:\(absentServer.id.uuidString)": .keepBothRemapped,
      "pushNotifications": .useBackup,
    ]
    let previewItems = SettingsRestoreSheet.previewCredentialsRequiringReentry(
      in: preview, conflictChoices: choices
    )
    #expect(
      previewItems.map(\.id).sorted()
        == [
          "pushChannelSecret:\(deniedChannel.id.uuidString)",
          "serverPassword:\(deniedServer.id.uuidString)",
        ].sorted()
    )

    let commitResult = await targetState.commitSettingsRestore(
      preview: preview, conflictChoices: choices, acknowledgedWeakeningIDs: []
    )
    guard case .success(let committed) = commitResult else {
      Issue.record("Expected commit success, got \(commitResult)")
      return
    }
    let remappedDeniedID = try #require(committed.profileIDRemap[deniedServer.id])
    let remappedAbsentID = try #require(committed.profileIDRemap[absentServer.id])
    #expect(remappedDeniedID != deniedServer.id)
    #expect(remappedAbsentID != absentServer.id)

    let expectedIDs = [
      "pushChannelSecret:\(deniedChannel.id.uuidString)",
      "serverPassword:\(remappedDeniedID.uuidString)",
    ].sorted()
    #expect(committed.safetyHoldState.credentialsRequiringReentry.map(\.id).sorted() == expectedIDs)
    #expect(
      targetState.restoreSafetyHold.credentialsRequiringReentry.map(\.id).sorted() == expectedIDs)
    #expect(targetState.restoreSafetyHold.isPushChannelHeld(deniedChannel.id))
    #expect(!targetState.restoreSafetyHold.isPushChannelHeld(absentChannel.id))

    // Simulate app relaunch backed by the same UserDefaults.
    let relaunched = AppState(
      transport: CountingRPCTransport(),
      userDefaults: targetDefaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: targetCreds,
      rssFileURL: tempDir.appendingPathComponent("target-rss.json"),
      pushSecretStore: targetCreds,
      launchAtLoginService: NoopLaunchAtLoginService(),
      appearanceApplier: NoopAppearanceApplier(),
      languageApplier: NoopLanguageApplier(),
      clipboardWriter: NoopClipboardWriter(),
      externalURLOpener: NoopExternalURLOpener(),
      backupStorage: storage
    )
    defer { relaunched.stopPolling() }
    #expect(
      relaunched.restoreSafetyHold.credentialsRequiringReentry.map(\.id).sorted() == expectedIDs)
    #expect(relaunched.restoreSafetyHold.isPushChannelHeld(deniedChannel.id))
    #expect(!relaunched.restoreSafetyHold.isPushChannelHeld(absentChannel.id))
    #expect(relaunched.restoreSafetyHold.isProfileHeld(remappedDeniedID))
  }

  private func writePushChannelsBackup(
    _ channels: [PushChannelConfig],
    to directoryURL: URL,
    password: String
  ) throws -> URL {
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(isEnabled: true, channels: channels),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let storage = SettingsBackupStorage(directoryURL: directoryURL)
    _ = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: password,
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    return try #require(storage.activeArchiveURL())
  }

  @Test("Restoring a different push channel list clears obsolete recovery state")
  func restoreRemovingOnlyFailedPushChannelClearsRecoveryState() async throws {
    let tempDir = try makeTempDir("push-recovery-remove")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "push-recovery-remove")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let channelA = PushChannelConfig(
      id: UUID(), name: "Channel A", kind: .bark, isEnabled: true
    )
    let channelB = PushChannelConfig(
      id: UUID(), name: "Channel B", kind: .bark, isEnabled: true
    )
    let pushSecrets = InMemoryCredentialStore()
    let expectedSecretsA = PushChannelSecrets(barkDeviceKey: "key-a")
    func decodedSecrets(for id: UUID) throws -> PushChannelSecrets? {
      guard let raw = pushSecrets.secretSnapshot()[id.uuidString] else { return nil }
      return try JSONDecoder().decode(PushChannelSecrets.self, from: Data(raw.utf8))
    }
    let state = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: pushSecrets,
      backupStorage: SettingsBackupStorage(
        directoryURL: tempDir.appendingPathComponent("live-backups", isDirectory: true)
      )
    )
    defer { state.stopPolling() }
    await state.waitForInitialRSSLoad()

    try state.savePushChannel(channelA, secrets: PushChannelSecrets(barkDeviceKey: "key-a"))
    #expect(try decodedSecrets(for: channelA.id) == expectedSecretsA)
    let revisionA = UUID()
    state.notificationsPush.credentialRevisions[channelA.id] = revisionA
    state.pushTestingChannelIDs.insert(channelA.id)

    let denied = KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    pushSecrets.setForcedLoadError(denied, forKey: channelA.id.uuidString)
    #expect(!state.retryPushChannelCredentialAccess(for: channelA.id))
    // Restore revision after retryPushChannelCredentialAccess clears it on load error.
    state.notificationsPush.credentialRevisions[channelA.id] = revisionA
    #expect(state.pushCredentialFailures[channelA.id]?.kind == .denied)
    #expect(state.pushTestResultsByChannelID[channelA.id]?.credentialFailure?.kind == .denied)
    #expect(state.hasKeychainRecoveryIssues)
    #expect(state.keychainRecoveryIssueCount == 1)

    let archiveURL = try writePushChannelsBackup(
      [channelB],
      to: tempDir.appendingPathComponent("backup-b", isDirectory: true),
      password: "PushPassword#1"
    )
    let preview = try await state.previewSettingsRestore(
      at: archiveURL, password: "PushPassword#1"
    ).get()

    // Failed restore must leave channel A's recovery state untouched.
    let failedCommit = await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: [],
      beforeUserDefaultsWriteHook: {
        throw SettingsBackupError.storageFailed("injected failure")
      }
    )
    if case .success = failedCommit {
      Issue.record("Expected commitSettingsRestore to fail when write hook throws")
    }
    #expect(state.pushCredentialFailures[channelA.id]?.kind == .denied)
    #expect(state.pushTestResultsByChannelID[channelA.id] != nil)
    #expect(state.notificationsPush.credentialRevisions[channelA.id] == revisionA)
    #expect(state.pushTestingChannelIDs.contains(channelA.id))

    // Successful replacement removes channel A and clears its recovery, test, and revision state.
    _ = try await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()

    #expect(state.pushNotificationSettings.channels.map(\.id) == [channelB.id])
    #expect(state.pushCredentialFailures.isEmpty)
    #expect(!state.hasKeychainRecoveryIssues)
    #expect(state.keychainRecoveryIssueCount == 0)
    #expect(state.pushTestResultsByChannelID[channelA.id] == nil)
    #expect(state.notificationsPush.credentialRevisions[channelA.id] == nil)
    #expect(!state.pushTestingChannelIDs.contains(channelA.id))
    #expect(try decodedSecrets(for: channelA.id) == expectedSecretsA)

    state.retryAllKeychainCredentialAccess()
    #expect(state.pushCredentialFailures.isEmpty)
    #expect(!state.hasKeychainRecoveryIssues)
  }

  @Test("Restoring push channels preserves recovery state for surviving channels only")
  func restoreRetainingFailedPushChannelPreservesItsRecoveryState() async throws {
    let tempDir = try makeTempDir("push-recovery-retain")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "push-recovery-retain")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let channelA = PushChannelConfig(
      id: UUID(), name: "Channel A", kind: .bark, isEnabled: true
    )
    let channelB = PushChannelConfig(
      id: UUID(), name: "Channel B", kind: .bark, isEnabled: true
    )
    let channelC = PushChannelConfig(
      id: UUID(), name: "Channel C", kind: .bark, isEnabled: true
    )
    let pushSecrets = InMemoryCredentialStore()
    let expectedSecretsA = PushChannelSecrets(barkDeviceKey: "key-a")
    let expectedSecretsC = PushChannelSecrets(barkDeviceKey: "key-c")
    func decodedSecrets(for id: UUID) throws -> PushChannelSecrets? {
      guard let raw = pushSecrets.secretSnapshot()[id.uuidString] else { return nil }
      return try JSONDecoder().decode(PushChannelSecrets.self, from: Data(raw.utf8))
    }
    let state = AppState(
      transport: CountingRPCTransport(),
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      rssFileURL: tempDir.appendingPathComponent("rss.json"),
      pushSecretStore: pushSecrets,
      backupStorage: SettingsBackupStorage(
        directoryURL: tempDir.appendingPathComponent("live-backups", isDirectory: true)
      )
    )
    defer { state.stopPolling() }
    await state.waitForInitialRSSLoad()

    try state.savePushChannel(channelA, secrets: PushChannelSecrets(barkDeviceKey: "key-a"))
    try state.savePushChannel(channelC, secrets: PushChannelSecrets(barkDeviceKey: "key-c"))
    let revisionA = UUID()
    let revisionC = UUID()

    let locked = KeychainCredentialStoreError.unexpectedStatus(errSecInteractionNotAllowed)
    pushSecrets.setForcedLoadError(locked, forKey: channelA.id.uuidString)
    pushSecrets.setForcedLoadError(locked, forKey: channelC.id.uuidString)
    #expect(!state.retryPushChannelCredentialAccess(for: channelA.id))
    #expect(!state.retryPushChannelCredentialAccess(for: channelC.id))
    state.notificationsPush.credentialRevisions[channelA.id] = revisionA
    state.notificationsPush.credentialRevisions[channelC.id] = revisionC
    #expect(state.keychainRecoveryIssueCount == 2)

    let archiveURL = try writePushChannelsBackup(
      [channelA, channelB],
      to: tempDir.appendingPathComponent("backup-ab", isDirectory: true),
      password: "PushPassword#2"
    )
    let preview = try await state.previewSettingsRestore(
      at: archiveURL, password: "PushPassword#2"
    ).get()
    _ = try await state.commitSettingsRestore(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()

    #expect(state.pushNotificationSettings.channels.map(\.id) == [channelA.id, channelB.id])
    #expect(state.hasKeychainRecoveryIssues)
    #expect(state.keychainRecoveryIssueCount == 1)
    #expect(state.pushCredentialFailures[channelA.id]?.kind == .locked)
    #expect(state.pushTestResultsByChannelID[channelA.id]?.credentialFailure?.kind == .locked)
    #expect(state.notificationsPush.credentialRevisions[channelA.id] == revisionA)
    #expect(state.pushCredentialFailures[channelC.id] == nil)
    #expect(state.pushTestResultsByChannelID[channelC.id] == nil)
    #expect(state.notificationsPush.credentialRevisions[channelC.id] == nil)
    #expect(try decodedSecrets(for: channelA.id) == expectedSecretsA)
    #expect(try decodedSecrets(for: channelC.id) == expectedSecretsC)
  }

  private actor Issue493RSSHTTPTransport: RSSHTTPTransport {
    private var requestedURLs: [String] = []
    private var feedXMLByPasskey: [String: String] = [:]

    func setFeedXML(_ xml: String, forPasskey passkey: String) {
      feedXMLByPasskey[passkey] = xml
    }

    func requestedURLStrings() -> [String] {
      requestedURLs
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = request.url ?? URL(fileURLWithPath: "/")
      requestedURLs.append(url.absoluteString)
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let passkey =
        components?.queryItems?.first(where: { $0.name == "passkey" })?.value ?? "unknown"
      let xml = feedXMLByPasskey[passkey] ?? ""
      let response =
        HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Content-Type": "application/rss+xml"]
        ) ?? URLResponse()
      return (Data(xml.utf8), response)
    }
  }

  private actor Issue493RPCTransport: RPCTransport {
    private var addedHashes: [String] = []

    func torrentAddCount() -> Int {
      addedHashes.count
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let url = request.url ?? URL(fileURLWithPath: "/")
      let body =
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        ?? [:]
      let method = body["method"] as? String ?? ""
      let payload: [String: Any]
      switch method {
      case "session-get":
        payload = [
          "result": "success",
          "arguments": [
            "version": "4.0.5",
            "rpc-version": 17,
            "download-dir": "/downloads",
            "dht-enabled": false,
            "pex-enabled": false,
            "lpd-enabled": false,
          ],
        ]
      case "torrent-add":
        let args = body["arguments"] as? [String: Any] ?? [:]
        let filename = args["filename"] as? String ?? ""
        addedHashes.append(filename)
        payload = [
          "result": "success",
          "arguments": [
            "torrent-added": [
              "id": 100 + addedHashes.count,
              "name": "Added.Release",
              "hashString": String(format: "%040d", addedHashes.count),
            ]
          ],
        ]
      default:
        payload = ["result": "success", "arguments": ["torrents": []]]
      }
      let data = try JSONSerialization.data(withJSONObject: payload)
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
      return (data, response ?? URLResponse())
    }
  }

  private func makeIssue493RSSXML(items: [(id: String, title: String, hash: String)]) -> String {
    let entries = items.map { item in
      """
      <item>
        <title>\(item.title)</title>
        <guid>\(item.id)</guid>
        <magnetURI>magnet:?xt=urn:btih:\(item.hash)</magnetURI>
      </item>
      """
    }.joined(separator: "\n")
    return """
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Tracker RSS</title>
          \(entries)
        </channel>
      </rss>
      """
  }

  private func makeRestoredTwoPasskeyFeedFixture(
    scope: String,
    tempDir: URL,
    feedID: UUID,
    secretA: String,
    secretB: String,
    profileCreds: InMemoryCredentialStore,
    rssCreds: InMemoryCredentialStore,
    rssTransport: Issue493RSSHTTPTransport,
    rpcTransport: Issue493RPCTransport,
    defaults: UserDefaults,
    corruptOnlyFeed: RSSFeed? = nil
  ) async throws -> (AppState, SettingsBackupStorage, URL, String, String) {
    let profile = ServerProfile(
      id: UUID(),
      name: "Local Server",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: profileCreds)
    try profileStore.upsertProfile(profile, credentialUpdate: .keep)
    profileStore.setSelectedProfileID(profile.id)

    let urlA = "https://tracker.example/rss.php?passkey=\(secretA)"
    let urlB = "https://tracker.example/rss.php?passkey=\(secretB)"
    let preview = SensitiveTextRedactor.redactTrackerURL(urlA)
    #expect(preview == SensitiveTextRedactor.redactTrackerURL(urlB))
    #expect(!preview.contains(secretA))
    #expect(!preview.contains(secretB))

    let ruleA = RSSFilterRule(
      id: UUID(),
      name: "Account A Rule",
      isEnabled: true,
      matchMode: .keywords,
      includePattern: "AccountA",
      excludePattern: "",
      caseSensitive: false,
      addPaused: false
    )
    let ruleB = RSSFilterRule(
      id: UUID(),
      name: "Account B Rule",
      isEnabled: true,
      matchMode: .keywords,
      includePattern: "AccountB",
      excludePattern: "",
      caseSensitive: false,
      addPaused: false
    )

    let backupFeed = BackupRSSFeed(
      id: feedID,
      name: "Shared Tracker",
      redactedURLPreview: preview,
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [ruleA],
      hadStoredFeedURL: true
    )
    let localFeed = RSSFeed(
      id: feedID,
      name: "Shared Tracker",
      redactedURLPreview: preview,
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [ruleB],
      seenItemKeys: ["already-seen-1"],
      hasCompletedInitialBaseline: true
    )

    let rssFileURL = tempDir.appendingPathComponent("rss-\(scope).json")
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: AppState.Keys.rssFeeds,
      credentialStore: rssCreds,
      fileURL: rssFileURL
    )
    try rssCreds.savePassword(urlB, for: feedID)
    var initialFeeds = [localFeed]
    if let corruptOnlyFeed {
      initialFeeds.append(corruptOnlyFeed)
    }
    try rssStore.saveFeeds(initialFeeds)
    try rssStore.flush()

    let backupStorage = SettingsBackupStorage(
      directoryURL: tempDir.appendingPathComponent("backups-\(scope)", isDirectory: true)
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.6.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [backupFeed],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    _ = try backupStorage.writeAndVerifyGeneration(
      payload: payload,
      password: "AppPassword#493",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let archiveURL = try #require(backupStorage.activeArchiveURL())

    let state = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: profileCreds,
      rssCredentialStore: rssCreds,
      rssHTTPTransport: rssTransport,
      rssFileURL: rssFileURL,
      backupStorage: backupStorage
    )
    await state.waitForInitialRSSLoad()
    state.connectionState = .connected
    state.ptSafeModeEnabled = true

    let previewResult = try await state.previewSettingsRestore(
      at: archiveURL, password: "AppPassword#493"
    ).get()
    _ = try await state.commitSettingsRestore(
      preview: previewResult,
      conflictChoices: ["rss:\(feedID.uuidString)": .useBackup],
      acknowledgedWeakeningIDs: []
    ).get()
    return (state, backupStorage, rssFileURL, urlA, urlB)
  }

  private func waitForPendingRSSWrites(_ state: AppState, feedID: UUID) async throws {
    let deadline = Date().addingTimeInterval(5)
    while state.hasPendingRSSSave || state.hasPendingRSSURLReplacement(for: feedID) {
      if Date() > deadline {
        throw WaitTimeoutError(description: "Timed out waiting for RSS save completion.")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  private func waitForFailedRSSWrite(_ state: AppState) async throws {
    let deadline = Date().addingTimeInterval(5)
    while state.lastRSSPersistErrorMessage == nil {
      if Date() > deadline {
        throw WaitTimeoutError(description: "Timed out waiting for failed RSS save.")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  @Test("Same-UUID two-passkey RSS restore stays held across global enable and relaunch")
  func sameUUIDTwoPasskeyRSSRestoreReentryFlow() async throws {
    let tempDir = try makeTempDir("rss-493-reentry")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-493-reentry")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let feedID = UUID()
    let secretA = "PASSKEY_ACCOUNT_A_9f8e7d6c"
    let secretB = "PASSKEY_ACCOUNT_B_1a2b3c4d"
    let profileCreds = InMemoryCredentialStore()
    let rssCreds = InMemoryCredentialStore()
    let rssTransport = Issue493RSSHTTPTransport()
    let rpcTransport = Issue493RPCTransport()
    let corruptOnlyFeed = RSSFeed(
      id: UUID(),
      name: "Other Feed",
      redactedURLPreview: "https://other.example/rss",
      pollIntervalMinutes: 15,
      isEnabled: true
    )

    let (state, backupStorage, rssFileURL, urlA, _) = try await makeRestoredTwoPasskeyFeedFixture(
      scope: "reentry",
      tempDir: tempDir,
      feedID: feedID,
      secretA: secretA,
      secretB: secretB,
      profileCreds: profileCreds,
      rssCreds: rssCreds,
      rssTransport: rssTransport,
      rpcTransport: rpcTransport,
      defaults: defaults,
      corruptOnlyFeed: corruptOnlyFeed
    )
    defer { state.stopPolling() }

    // Simulate corrupt-hold recovery also holding the unrelated feed (no URL reentry item).
    state.restoreSafetyHold.heldRSSFeedIDs.insert(corruptOnlyFeed.id)
    state.restoreSafetyHold.save(to: defaults)

    #expect(state.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    #expect(!state.restoreSafetyHold.hasPendingRSSFeedURLReentry(corruptOnlyFeed.id))
    #expect(state.releasableRestoredRSSFeedIDs == [corruptOnlyFeed.id])

    // Global enable releases only the feed without pending URL reentry.
    state.releaseAllRestoredRSSFeedsHold()
    #expect(!state.restoreSafetyHold.isRSSFeedHeld(corruptOnlyFeed.id))
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(state.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    #expect(!state.canPollRSSFeed(id: feedID))

    // Single release and summary dismissal must also refuse to clear the URL hold.
    state.releaseRestoredRSSFeedHold(id: feedID)
    state.dismissRestoreSafetyHoldSummaryIfCleared()
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(state.restoreSafetyHold.hasAnyActiveHold)

    // Saving unrelated metadata with blank URL keeps the hold intact.
    if let feed = state.rssFeeds.first(where: { $0.id == feedID }) {
      var renamed = feed
      renamed.name = "Shared Tracker Renamed"
      #expect(state.saveRSSFeed(renamed, rawURL: ""))
      try await waitForPendingRSSWrites(state, feedID: feedID)
    }
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Relaunch preserves hold and blocks polling (zero HTTP requests).
    let relaunched = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: profileCreds,
      rssCredentialStore: rssCreds,
      rssHTTPTransport: rssTransport,
      rssFileURL: rssFileURL,
      backupStorage: backupStorage
    )
    defer { relaunched.stopPolling() }
    await relaunched.waitForInitialRSSLoad()
    relaunched.connectionState = .connected
    relaunched.ptSafeModeEnabled = true

    #expect(relaunched.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(relaunched.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    #expect(await relaunched.pollRSSFeed(id: feedID) == nil)
    await relaunched.pollAllEnabledRSSFeeds(dueOnly: false)
    #expect(await rssTransport.requestedURLStrings().isEmpty)
    #expect(await rpcTransport.torrentAddCount() == 0)

    // A failed URL replacement keeps the hold active.
    let feedForEdit = try #require(relaunched.rssFeeds.first(where: { $0.id == feedID }))
    rssCreds.setForcedSaveError(
      KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    #expect(relaunched.saveRSSFeed(feedForEdit, rawURL: urlA))
    try await waitForFailedRSSWrite(relaunched)
    rssCreds.setForcedSaveError(nil)
    #expect(relaunched.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(relaunched.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))

    // Re-entering account A's URL commits and releases the hold while preserving seen keys.
    #expect(relaunched.saveRSSFeed(feedForEdit, rawURL: urlA))
    try await waitForPendingRSSWrites(relaunched, feedID: feedID)
    #expect(!relaunched.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(!relaunched.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    #expect(!relaunched.restoreSafetyHold.hasAnyActiveHold)
    let afterReentry = try #require(relaunched.rssFeeds.first(where: { $0.id == feedID }))
    #expect(afterReentry.seenItemKeys.contains("already-seen-1"))
    #expect(!afterReentry.hasCompletedInitialBaseline)

    // First poll establishes baseline from account A (zero adds), preserving seen keys.
    await rssTransport.setFeedXML(
      makeIssue493RSSXML(items: [
        (id: "a-base", title: "AccountA.Baseline", hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
      ]),
      forPasskey: secretA
    )
    let poll1 = try #require(await relaunched.pollRSSFeed(id: feedID))
    #expect(poll1.addedCount == 0)
    #expect(await rpcTransport.torrentAddCount() == 0)
    let afterPoll1 = try #require(relaunched.rssFeeds.first(where: { $0.id == feedID }))
    #expect(afterPoll1.seenItemKeys.contains("already-seen-1"))
    #expect(afterPoll1.seenItemKeys.count == 2)
    #expect(afterPoll1.hasCompletedInitialBaseline)

    // Second poll after baseline auto-adds new item from account A under A's rule.
    await rssTransport.setFeedXML(
      makeIssue493RSSXML(items: [
        (
          id: "a-base", title: "AccountA.Baseline", hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        ),
        (id: "a-new", title: "AccountA.New.Item", hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
      ]),
      forPasskey: secretA
    )
    let poll2 = try #require(await relaunched.pollRSSFeed(id: feedID))
    #expect(poll2.addedCount == 1)
    #expect(await rpcTransport.torrentAddCount() == 1)
    let requested = await rssTransport.requestedURLStrings()
    #expect(requested.allSatisfy { $0.contains(secretA) && !$0.contains(secretB) })

    // Neither secret may appear in persisted hold, feed metadata, or notices.
    let encodedFeeds = String(
      decoding: try JSONEncoder().encode(relaunched.rssFeeds), as: UTF8.self)
    let encodedHold = String(
      decoding: try JSONEncoder().encode(relaunched.restoreSafetyHold), as: UTF8.self
    )
    let combined = encodedFeeds + encodedHold + (relaunched.actionNotice?.message ?? "")
    #expect(!combined.contains(secretA))
    #expect(!combined.contains(secretB))
  }

  @Test("Same-UUID two-passkey RSS restore requires matching source verification to keep local URL")
  func sameUUIDTwoPasskeyRSSRestoreExplicitVerificationFlow() async throws {
    let tempDir = try makeTempDir("rss-493-verify")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-493-verify")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let feedID = UUID()
    let secretA = "PASSKEY_ACCOUNT_A_55667788"
    let secretB = "PASSKEY_ACCOUNT_B_11223344"
    let profileCreds = InMemoryCredentialStore()
    let rssCreds = InMemoryCredentialStore()
    let rssTransport = Issue493RSSHTTPTransport()
    let rpcTransport = Issue493RPCTransport()

    let (state, _, _, _, _) = try await makeRestoredTwoPasskeyFeedFixture(
      scope: "verify",
      tempDir: tempDir,
      feedID: feedID,
      secretA: secretA,
      secretB: secretB,
      profileCreds: profileCreds,
      rssCreds: rssCreds,
      rssTransport: rssTransport,
      rpcTransport: rpcTransport,
      defaults: defaults
    )
    defer { state.stopPolling() }

    // Inspecting returns redacted preview + SHA-256 fingerprint without leaking secrets.
    let verification = try state.loadRSSFeedSourceVerification(for: feedID)
    #expect(!verification.redactedURLPreview.contains(secretA))
    #expect(!verification.redactedURLPreview.contains(secretB))
    #expect(!verification.fingerprint.contains(secretA))
    #expect(!verification.fingerprint.contains(secretB))
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Wrong fingerprint fails closed and keeps the hold active.
    #expect(!state.confirmRestoredRSSFeedSource(id: feedID, expectedFingerprint: "deadbeef"))
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Missing or unreadable URL fails closed.
    rssCreds.setForcedLoadError(
      KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed),
      for: feedID
    )
    #expect(
      !state.confirmRestoredRSSFeedSource(
        id: feedID, expectedFingerprint: verification.fingerprint
      )
    )
    rssCreds.setForcedLoadError(nil, for: feedID)
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Confirming with matching fingerprint releases the hold and preserves seen keys.
    #expect(
      state.confirmRestoredRSSFeedSource(
        id: feedID, expectedFingerprint: verification.fingerprint
      )
    )
    #expect(!state.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(!state.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    let confirmedFeed = try #require(state.rssFeeds.first(where: { $0.id == feedID }))
    #expect(confirmedFeed.seenItemKeys.contains("already-seen-1"))
    #expect(!confirmedFeed.hasCompletedInitialBaseline)

    // Poll 1 baselines from local account B (0 adds), preserving seen keys.
    await rssTransport.setFeedXML(
      makeIssue493RSSXML(items: [
        (
          id: "b-base", title: "AccountA.FromB.Base",
          hash: "cccccccccccccccccccccccccccccccccccccccc"
        )
      ]),
      forPasskey: secretB
    )
    let poll1Result = await state.pollRSSFeed(id: feedID)
    let canPoll1 = state.canPollRSSFeed(id: feedID)
    let isHeld1 = state.restoreSafetyHold.isRSSFeedHeld(feedID)
    let profileHeld1 = state.restoreSafetyHold.isProfileHeld(state.selectedProfileID)
    let notice1 = state.actionNotice?.message ?? "nil"
    let err1 = state.rssFeeds.first(where: { $0.id == feedID })?.lastErrorMessage ?? "nil"
    let poll1Diag =
      "canPoll=\(canPoll1) held=\(isHeld1) profileHeld=\(profileHeld1) "
      + "notice=\(notice1) err=\(err1)"
    let poll1 = try #require(poll1Result, Comment(rawValue: poll1Diag))
    #expect(poll1.addedCount == 0)
    #expect(await rpcTransport.torrentAddCount() == 0)
    let afterPoll1 = try #require(state.rssFeeds.first(where: { $0.id == feedID }))
    #expect(afterPoll1.seenItemKeys.contains("already-seen-1"))
    #expect(afterPoll1.seenItemKeys.count == 2)
    #expect(afterPoll1.hasCompletedInitialBaseline)

    // Poll 2 auto-adds new item from local account B matching restored rule A.
    await rssTransport.setFeedXML(
      makeIssue493RSSXML(items: [
        (
          id: "b-base", title: "AccountA.FromB.Base",
          hash: "cccccccccccccccccccccccccccccccccccccccc"
        ),
        (
          id: "b-new", title: "AccountA.FromB.New", hash: "dddddddddddddddddddddddddddddddddddddddd"
        ),
      ]),
      forPasskey: secretB
    )
    let poll2 = try #require(await state.pollRSSFeed(id: feedID))
    #expect(poll2.addedCount == 1)
    #expect(await rpcTransport.torrentAddCount() == 1)
    let requested = await rssTransport.requestedURLStrings()
    #expect(requested.allSatisfy { $0.contains(secretB) && !$0.contains(secretA) })

    // Neither secret may appear in persisted hold, feed metadata, or notices.
    let encodedFeeds = String(decoding: try JSONEncoder().encode(state.rssFeeds), as: UTF8.self)
    let encodedHold = String(
      decoding: try JSONEncoder().encode(state.restoreSafetyHold), as: UTF8.self
    )
    let combined = encodedFeeds + encodedHold + (state.actionNotice?.message ?? "")
    #expect(!combined.contains(secretA))
    #expect(!combined.contains(secretB))
  }

  @Test("Held restored RSS feed blocks preview fetch, mark-all-seen, and invalid confirmations")
  func heldRestoredRSSFeedGuardsAndForcedRebaseline() async throws {
    let tempDir = try makeTempDir("rss-493-guards")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-493-guards")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let feedID = UUID()
    let secretA = "PASSKEY_ACCOUNT_A_guard111"
    let secretB = "PASSKEY_ACCOUNT_B_guard222"
    let profileCreds = InMemoryCredentialStore()
    let rssCreds = InMemoryCredentialStore()
    let rssTransport = Issue493RSSHTTPTransport()
    let rpcTransport = Issue493RPCTransport()

    let (state, _, _, urlA, _) = try await makeRestoredTwoPasskeyFeedFixture(
      scope: "guards",
      tempDir: tempDir,
      feedID: feedID,
      secretA: secretA,
      secretB: secretB,
      profileCreds: profileCreds,
      rssCreds: rssCreds,
      rssTransport: rssTransport,
      rpcTransport: rpcTransport,
      defaults: defaults
    )
    defer { state.stopPolling() }

    // testFetchRSSFeed must not send the unverified local passkey over HTTP.
    let previewItems = await state.testFetchRSSFeed(id: feedID)
    #expect(previewItems.isEmpty)
    #expect(await rssTransport.requestedURLStrings().isEmpty)

    // markAllRSSItemsSeen must not flip hasCompletedInitialBaseline while held.
    state.rssPreviewItemsByFeedID[feedID] = [
      RSSFeedItem(
        id: "unverified-item",
        title: "Unverified Item",
        downloadURL: "https://tracker.example/dl/1.torrent",
        sizeBytes: 1024,
        publishedAt: nil
      )
    ]
    state.markAllRSSItemsSeen(forFeedID: feedID)
    let afterMark = try #require(state.rssFeeds.first(where: { $0.id == feedID }))
    #expect(!afterMark.hasCompletedInitialBaseline)
    #expect(afterMark.seenItemKeys == ["already-seen-1"])

    // Empty fingerprint fails closed.
    let verification = try state.loadRSSFeedSourceVerification(for: feedID)
    #expect(!state.confirmRestoredRSSFeedSource(id: feedID, expectedFingerprint: ""))
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Corrupt hold fails closed even with a matching fingerprint.
    state.restoreSafetyHold.holdAllAfterCorruptState = true
    #expect(
      !state.confirmRestoredRSSFeedSource(
        id: feedID, expectedFingerprint: verification.fingerprint
      )
    )
    state.restoreSafetyHold.holdAllAfterCorruptState = false
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Pending/suspended URL replacement fails closed even with a matching fingerprint.
    state.pendingRSSURLChanges[feedID] = RSSFeedStore.URLChange(replacement: urlA)
    #expect(
      !state.confirmRestoredRSSFeedSource(
        id: feedID, expectedFingerprint: verification.fingerprint
      )
    )
    state.pendingRSSURLChanges.removeValue(forKey: feedID)
    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))

    // Replacing a passkey on a held restored feed forces re-baseline even if baseline was true.
    guard let idx = state.rssFeeds.firstIndex(where: { $0.id == feedID }) else {
      Issue.record("Missing restored feed")
      return
    }
    state.rssFeeds[idx].hasCompletedInitialBaseline = true
    state.rssFeeds[idx].lastFetchedAt = Date()
    state.rssFeeds[idx].lastErrorMessage = "stale"
    #expect(state.saveRSSFeed(state.rssFeeds[idx], rawURL: urlA))
    try await waitForPendingRSSWrites(state, feedID: feedID)
    let afterReplace = try #require(state.rssFeeds.first(where: { $0.id == feedID }))
    #expect(!afterReplace.hasCompletedInitialBaseline)
    #expect(afterReplace.lastFetchedAt == nil)
    #expect(afterReplace.lastErrorMessage == nil)
    #expect(afterReplace.seenItemKeys == ["already-seen-1"])
    #expect(!state.restoreSafetyHold.isRSSFeedHeld(feedID))
  }

  @Test("Deleting a held RSS feed clears its hold when metadata persists despite Keychain failure")
  func deletingHeldRSSFeedClearsHoldAndPrunesOrphansOnRelaunch() async throws {
    let tempDir = try makeTempDir("rss-493-delete")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (defaults, suite) = try TestUserDefaults.makeIsolated(scope: "rss-493-delete")
    defer { TestUserDefaults.cleanup(defaults: defaults, suiteName: suite) }

    let feedID = UUID()
    let profileCreds = InMemoryCredentialStore()
    let rssCreds = InMemoryCredentialStore()
    let rssTransport = Issue493RSSHTTPTransport()
    let rpcTransport = Issue493RPCTransport()

    let (state, backupStorage, rssFileURL, _, _) = try await makeRestoredTwoPasskeyFeedFixture(
      scope: "delete",
      tempDir: tempDir,
      feedID: feedID,
      secretA: "PASSKEY_ACCOUNT_A_del11111",
      secretB: "PASSKEY_ACCOUNT_B_del22222",
      profileCreds: profileCreds,
      rssCreds: rssCreds,
      rssTransport: rssTransport,
      rpcTransport: rpcTransport,
      defaults: defaults
    )
    defer { state.stopPolling() }

    #expect(state.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(state.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))

    // Force Keychain delete failure after JSON metadata without the feed is published.
    rssCreds.setForcedDeleteError(
      KeychainCredentialStoreError.unexpectedStatus(errSecAuthFailed)
    )
    state.deleteRSSFeed(id: feedID)
    try await waitForFailedRSSWrite(state)
    rssCreds.setForcedDeleteError(nil)

    #expect(state.rssFeeds.isEmpty)
    #expect(!state.restoreSafetyHold.isRSSFeedHeld(feedID))
    #expect(!state.restoreSafetyHold.hasPendingRSSFeedURLReentry(feedID))
    #expect(!state.restoreSafetyHold.hasAnyActiveHold)

    // Also verify relaunch prunes an orphaned .rssFeedURL hold when the JSON loads cleanly.
    let orphanID = UUID()
    RestoreSafetyHoldState(
      heldRSSFeedIDs: [orphanID],
      credentialsRequiringReentry: [
        CredentialReentryItem(kind: .rssFeedURL, targetID: orphanID, displayName: "Orphan")
      ]
    ).save(to: defaults)
    let relaunched = AppState(
      transport: rpcTransport,
      userDefaults: defaults,
      autoStartPolling: false,
      deferInteractiveStartup: true,
      notificationDeliverer: CountingNotificationDeliverer(),
      credentialStore: profileCreds,
      rssCredentialStore: rssCreds,
      rssHTTPTransport: rssTransport,
      rssFileURL: rssFileURL,
      backupStorage: backupStorage
    )
    defer { relaunched.stopPolling() }
    await relaunched.waitForInitialRSSLoad()
    #expect(!relaunched.restoreSafetyHold.hasPendingRSSFeedURLReentry(orphanID))
    #expect(!relaunched.restoreSafetyHold.heldRSSFeedIDs.contains(orphanID))
    #expect(!relaunched.restoreSafetyHold.hasAnyActiveHold)
  }
}
