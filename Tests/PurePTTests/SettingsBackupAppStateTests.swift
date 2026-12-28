import Foundation
import PurePTCore
import Testing

@testable import PurePT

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
    ]
    for mode in [
      AppLanguageMode.english, AppLanguageMode.spanish, AppLanguageMode.simplifiedChinese,
    ] {
      L10n.withLanguageMode(mode) {
        for key in keys {
          let localized = L10n.string(key)
          #expect(!localized.isEmpty)
        }
      }
    }
  }
}
