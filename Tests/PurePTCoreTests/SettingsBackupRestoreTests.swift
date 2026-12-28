import Foundation
import Testing

@testable import PurePTCore

@Suite("SettingsBackupRestoreTests")
struct SettingsBackupRestoreTests {
  private static let testIterations = EncryptedArchiveContainer.minimumPBKDF2Iterations

  private func makeTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "purept-restore-test-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func makeIsolatedDefaults(_ label: String) throws -> (UserDefaults, String) {
    let suite = "com.purept.tests.backup.\(label).\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
  }

  private func writeBackupArchive(
    to dir: URL,
    payload: SettingsBackupPayload,
    password: String = "RestorePass#99"
  ) throws -> URL {
    let storage = SettingsBackupStorage(directoryURL: dir)
    _ = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: password,
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    return try #require(storage.activeArchiveURL())
  }

  @Test("Clean Mac restore flags home-folder/mount warnings and holds all restored items")
  func cleanMacRestore() throws {
    let dir = try makeTempDir("clean")
    defer { try? FileManager.default.removeItem(at: dir) }

    let p1 = BackupServerProfile(
      id: UUID(),
      name: "Home NAS",
      host: "192.168.1.10",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "alice",
      downloadDirPresets: ["/data/downloads"],
      remotePathMappings: [
        RemotePathMapping(
          remotePrefix: "/data/downloads",
          localMountPrefix: "/Volumes/MissingNAS-\(UUID().uuidString)/downloads"
        )
      ],
      fleetMonitoringEnabled: true,
      engine: .transmission,
      hadStoredCredential: true
    )
    let p2 = BackupServerProfile(
      id: UUID(),
      name: "Seedbox",
      host: "seed.example.org",
      port: 443,
      rpcPath: "/api/v2",
      useHTTPS: true,
      username: "bob",
      downloadDirPresets: [],
      remotePathMappings: [],
      fleetMonitoringEnabled: false,
      engine: .qbittorrent,
      hadStoredCredential: true
    )
    let feed = BackupRSSFeed(
      id: UUID(),
      name: "Movies RSS",
      redactedURLPreview: "https://tracker.example/rss?passkey=REDACTED",
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [],
      hadStoredFeedURL: true
    )
    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [p1, p2],
      selectedProfileID: p1.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(
        trackerOverrides: [
          TrackerHitAndRunOverride(
            trackerHost: "tracker.example",
            rule: HitAndRunRule(isEnabled: true, minimumSeedHours: 100, targetRatio: 1.5)
          )
        ]
      ),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [feed],
      watchFolder: BackupWatchFolderSettings(
        isEnabled: true,
        folderPath: "/Users/oldmac/Downloads/watch",
        importMode: "autoAdd",
        autoAddPaused: true
      ),
      notifications: NotificationSettings(isEnabled: true),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )

    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let emptyLive = LiveSettingsSnapshot(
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
      pushNotifications: PushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences()
    )

    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: emptyLive,
      homeDirectoryPath: "/Users/newmac"
    )
    #expect(preview.folderWarnings.contains { $0.kind == .differentHomeFolder })
    #expect(preview.folderWarnings.contains { $0.kind == .unmountedVolume })

    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: []
    )
    #expect(plan.finalProfiles.count == 2)
    #expect(plan.finalRSSFeeds.count == 1)
    #expect(plan.finalRSSFeeds[0].hasCompletedInitialBaseline == false)
    #expect(plan.safetyHoldState.heldProfileIDs == Set([p1.id, p2.id]))
    #expect(plan.safetyHoldState.heldRSSFeedIDs == Set([feed.id]))
    #expect(plan.safetyHoldState.holdWatchFolder == true)
    #expect(plan.safetyHoldState.holdOutgoingNotifications == true)
  }

  @Test(
    "ID collision remaps profile, selectedProfileID, and watch destinations safely"
  )
  func idCollisionRemappingAndIdempotency() throws {
    let dir = try makeTempDir("collision")
    defer { try? FileManager.default.removeItem(at: dir) }

    let sharedID = UUID()
    let localProfile = ServerProfile(
      id: sharedID,
      name: "NAS",
      host: "local-nas.lan",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "local",
      password: ""
    )
    let incomingProfile = BackupServerProfile(
      id: sharedID,
      name: "NAS",
      host: "remote-box.example",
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
      selectedProfileID: sharedID,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(
        isEnabled: true,
        folderPath: "/tmp/watch",
        importMode: "autoAdd",
        autoAddPaused: true,
        discoveredDestinations: [
          sharedID: BackupDiscoveredDestination(
            engine: .transmission,
            endpoint: incomingProfile.normalizedEndpointKey,
            path: "/remote/downloads"
          )
        ]
      ),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)

    let live = LiveSettingsSnapshot(
      serverProfiles: [localProfile],
      selectedProfileID: sharedID,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: PushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences()
    )
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: live
    )
    let changedPolicy = try #require(preview.diffItems.first { $0.id == "watchFolder" })
    #expect(changedPolicy.detail.contains("folderPath"))
    #expect(changedPolicy.detail.contains("/tmp/watch"))
    #expect(throws: SettingsBackupError.self) {
      try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview, conflictChoices: [:], acknowledgedWeakeningIDs: [])
    }
    let collisionItem = try #require(
      preview.diffItems.first { $0.id == "profile:\(sharedID.uuidString)" }
    )
    #expect(collisionItem.status == .conflicting)
    #expect(collisionItem.isIDCollision == true)
    #expect(!collisionItem.availableChoices.contains(.useBackup))

    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview,
        conflictChoices: [
          "profile:\(sharedID.uuidString)": .useBackup,
          "watchFolder": .useBackup,
        ],
        acknowledgedWeakeningIDs: []
      )
    }

    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [
        "profile:\(sharedID.uuidString)": .keepBothRemapped,
        "watchFolder": .useBackup,
      ],
      acknowledgedWeakeningIDs: []
    )
    #expect(plan.finalProfiles.count == 2)
    var replay = live
    replay.serverProfiles = plan.finalProfiles
    replay.selectedProfileID = plan.finalSelectedProfileID
    replay.watchFolder = plan.finalWatchFolder
    let second = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: replay)
    let repeated = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: second,
      conflictChoices: [
        "profile:\(sharedID.uuidString)": .keepBothRemapped, "watchFolder": .useBackup,
      ],
      acknowledgedWeakeningIDs: [])
    #expect(repeated.finalProfiles == plan.finalProfiles)
    #expect(repeated.profileIDRemap == plan.profileIDRemap)
    #expect(repeated.finalWatchFolder == plan.finalWatchFolder)
    let remappedID = try #require(plan.profileIDRemap[sharedID])
    #expect(remappedID != sharedID)
    // The prior copy is itself being changed by this archive. It cannot be reused for A.
    var both = payload
    var replacement = incomingProfile
    replacement.id = remappedID
    replacement.name = "Updated"
    both.serverProfiles.append(replacement)
    let combined = try writeBackupArchive(to: dir, payload: both)
    let next = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: combined, password: "RestorePass#99", liveSnapshot: replay)
    let distinct = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: next,
      conflictChoices: [
        "profile:\(sharedID.uuidString)": .keepBothRemapped,
        "profile:\(remappedID.uuidString)": .useBackup, "watchFolder": .useBackup,
      ], acknowledgedWeakeningIDs: [])
    let firstFeed = BackupRSSFeed(
      id: UUID(), name: "Old", redactedURLPreview: "https://example.org/news",
      pollIntervalMinutes: 60, isEnabled: true, rules: [], hadStoredFeedURL: true)
    var otherFeed = firstFeed
    otherFeed.id = UUID()
    var localFeed = firstFeed.toRSSFeed()
    localFeed.name = "Local only"
    replay.rssFeeds = [localFeed, otherFeed.toRSSFeed()]
    otherFeed.name = "Changed"
    both.rssFeeds = [firstFeed, otherFeed]
    for _ in 0..<2 {
      both.serverProfiles.reverse()
      both.rssFeeds.reverse()
      let source = try writeBackupArchive(to: dir, payload: both)
      let choices: [String: RestoreConflictChoice] = [
        "profile:\(sharedID.uuidString)": .keepBothRemapped,
        "profile:\(remappedID.uuidString)": .useBackup, "watchFolder": .useBackup,
        "rss:\(firstFeed.id.uuidString)": .keepBothRemapped,
        "rss:\(otherFeed.id.uuidString)": .useBackup,
      ]
      func resolve(_ snapshot: LiveSettingsSnapshot) throws -> SettingsRestorePlan {
        let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
          archiveURL: source, password: "RestorePass#99", liveSnapshot: snapshot)
        return try SettingsBackupRestoreEngine.resolveRestorePlan(
          preview: preview, conflictChoices: choices, acknowledgedWeakeningIDs: [])
      }
      let imported = try resolve(replay)
      #expect(imported.finalRSSFeeds.count == 3)
      #expect(imported.finalProfiles.count == 3)
      #expect(Set(imported.rssFeedIDRemap.values).count == 2)
      var again = replay
      again.serverProfiles = imported.finalProfiles
      again.rssFeeds = imported.finalRSSFeeds
      again.selectedProfileID = imported.finalSelectedProfileID
      again.watchFolder = imported.finalWatchFolder
      let restored = try resolve(again)
      #expect(restored.rssFeedIDRemap == imported.rssFeedIDRemap)
      #expect(restored.profileIDRemap == imported.profileIDRemap)
      #expect(restored.finalSelectedProfileID == imported.finalSelectedProfileID)
      #expect(restored.finalWatchFolder == imported.finalWatchFolder)
    }
    // Only one of two incoming feeds can claim the same local subscription.
    var twin = firstFeed
    twin.id = UUID()
    both.rssFeeds = [firstFeed, twin]
    both.credentialsRequiringReentry = both.rssFeeds.map {
      CredentialReentryItem(kind: .rssFeedURL, targetID: $0.id, displayName: $0.name)
    }
    replay.rssFeeds = [firstFeed.toRSSFeed(withID: UUID())]
    let twinsURL = try writeBackupArchive(to: dir, payload: both)
    let twins = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: twinsURL, password: "RestorePass#99", liveSnapshot: replay)
    let additions = twins.diffItems.filter { $0.category == "rssFeed" && $0.status == .new }
    #expect(additions.map(\.id) == ["rss:\(twin.id.uuidString)"])
    let result = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: twins,
      conflictChoices: [
        "profile:\(sharedID.uuidString)": .keepBothRemapped,
        "profile:\(remappedID.uuidString)": .useBackup, "watchFolder": .useBackup,
      ], acknowledgedWeakeningIDs: [])
    #expect(result.safetyHoldState.heldRSSFeedIDs == [twin.id])
    #expect(result.finalRSSFeeds.count == 2)
    #expect(distinct.finalProfiles.count == 3)
    #expect(distinct.profileIDRemap[sharedID] != distinct.profileIDRemap[remappedID])
    #expect(plan.finalSelectedProfileID == remappedID)
    #expect(plan.finalWatchFolder.discoveredDestinations?[remappedID]?.path == "/remote/downloads")
  }

  @Test("Safety weakening flags require explicit acknowledgement and stale preview is rejected")
  func safetyWeakeningsAndStalePreview() throws {
    let dir = try makeTempDir("weak")
    let (defaults, suite) = try makeIsolatedDefaults("weak")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let payload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(isEnabled: false),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: false,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(moveToTrashAfterImport: true),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: dir.appendingPathComponent("rss.json")
    )
    let (live, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: live
    )
    #expect(preview.safetyWeakenings.count >= 4)

    do {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview,
        conflictChoices: [:],
        acknowledgedWeakeningIDs: []
      )
      Issue.record("Expected unacknowledgedSafetyWeakenings error")
    } catch SettingsBackupError.unacknowledgedSafetyWeakenings {
      // Expected.
    }

    let allAcked = Set(preview.safetyWeakenings.map(\.id))
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: allAcked
    )

    // Mutate live state before commit to trigger stalePreview.
    defaults.set(false, forKey: AppPersistenceKeys.confirmBeforeDelete)
    let committer = SettingsRestoreCommitter()
    #expect(throws: SettingsBackupError.stalePreview) {
      _ = try committer.commit(
        plan: plan,
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        rollbackDirectoryURL: dir.appendingPathComponent(".rollback")
      )
    }
  }

  @Test("Offline backup restores linked aliases on hold and preserves them for older archives")
  func trackerProfileRoundTrip() throws {
    let dir = try makeTempDir("tracker-backup")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (defaults, suite) = try makeIsolatedDefaults("tracker-backup")
    defer { defaults.removePersistentDomain(forName: suite) }
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let feeds = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "feeds", credentialStore: creds)
    func capture() throws -> (LiveSettingsSnapshot, SettingsBackupPayload) {
      try SettingsBackupCaptureService.captureLiveSnapshot(
        profileStore: store, rssFeedStore: feeds, userDefaults: defaults, pushSecretStore: nil,
        appVersion: "test")
    }
    let (empty, legacy) = try capture()
    let rule = TrackerHitAndRunOverride(trackerHost: "main.test", rule: .defaultPTRule)
    let policy = HitAndRunPolicy(trackerOverrides: [rule])
    let server = ServerProfile(name: "NAS", host: "nas.test", port: 9091)
    let tracker = TrackerProfile(
      displayName: "Site", hostRules: [TrackerHostRule(host: "https://alias.test/secret")],
      serverID: server.id, labels: ["test"], pausedPreference: .addPaused,
      linkedHitAndRunOverrideID: rule.id, unattendedRoutingEnabled: true)
    try store.saveProfiles([server])
    try store.saveHitAndRunPolicy(policy)
    let before = try capture().0
    try store.saveTrackerProfiles([tracker])
    let (live, payload) = try capture()
    #expect(live.stateFingerprint != before.stateFingerprint)
    #expect(payload.siteDefaults?.count == 1)
    let url = try writeBackupArchive(to: dir, payload: payload)
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: url, password: "RestorePass#99", liveSnapshot: empty)
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview, conflictChoices: [:], acknowledgedWeakeningIDs: [])
    let current = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: url, password: "RestorePass#99", liveSnapshot: live)
    #expect(current.diffItems.contains { $0.id == "policy:hitAndRun" && $0.status == .conflicting })
    #expect(current.safetyWeakenings.isEmpty)
    let remapped = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview, conflictChoices: [:], acknowledgedWeakeningIDs: [],
      reservedProfileIDs: [server.id])
    let moved = try #require(remapped.finalTrackerProfiles?.first)
    #expect(moved.serverID != server.id)
    #expect(moved.serverID == remapped.finalProfiles.first?.id)
    #expect(moved.routingHoldReasons.contains(.remappedDestination))
    #expect(!moved.unattendedRoutingEnabled)
    var invalid = payload
    invalid.siteDefaults = (payload.siteDefaults ?? []) + (payload.siteDefaults ?? [])
    #expect(throws: SettingsBackupError.self) {
      try SettingsBackupRestoreEngine.validatePayload(invalid)
    }
    try store.saveProfiles([])
    try store.saveHitAndRunPolicy(HitAndRunPolicy())
    defaults.removeObject(forKey: AppPersistenceKeys.trackerProfiles)
    _ = try SettingsRestoreCommitter().commit(
      plan: plan, profileStore: store, rssFeedStore: feeds, userDefaults: defaults,
      rollbackDirectoryURL: dir.appendingPathComponent(".rollback"))
    let restored = try #require(store.loadTrackerProfilesStrict()?.first)
    #expect(restored.linkedHitAndRunOverrideID == rule.id)
    #expect(restored.serverID == server.id)
    #expect(restored.hostRules == tracker.hostRules)
    #expect(restored.labels == tracker.labels)
    #expect(restored.pausedPreference == tracker.pausedPreference)
    #expect(restored.hasRoutingHold && !restored.unattendedRoutingEnabled)
    #expect(store.loadHitAndRunPolicy() == policy)
    let oldURL = try writeBackupArchive(to: dir, payload: legacy)
    let oldPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: oldURL, password: "RestorePass#99", liveSnapshot: try capture().0)
    let preserved = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: oldPreview, conflictChoices: [:], acknowledgedWeakeningIDs: [])
    #expect(preserved.finalTrackerProfiles == nil)
    #expect(preserved.finalHitAndRunPolicy == policy)
  }

  @Test("External pauses and new tracker exemptions require explicit review")
  func protectionChanges() throws {
    let dir = try makeTempDir("policy")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (defaults, suite) = try makeIsolatedDefaults("policy")
    defer { defaults.removePersistentDomain(forName: suite) }
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let feeds = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "feeds", credentialStore: creds)
    let (live, original) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: store, rssFeedStore: feeds, userDefaults: defaults, pushSecretStore: nil,
      appVersion: "test")
    var withOverride = live
    withOverride.hitAndRunPolicy.trackerOverrides = [
      TrackerHitAndRunOverride(trackerHost: "public.example", rule: .defaultPTRule)
    ]
    let removal = try writeBackupArchive(to: dir, payload: original)
    let removed = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: removal, password: "RestorePass#99", liveSnapshot: withOverride)
    #expect(removed.safetyWeakenings.contains { $0.id == "weak:hitAndRun" })
    for policy in [
      HitAndRunPolicy(allowExternalPauseOfProtected: true),
      HitAndRunPolicy(trackerOverrides: [
        TrackerHitAndRunOverride(trackerHost: "example.org", rule: HitAndRunRule(isEnabled: false))
      ]),
    ] {
      var payload = original
      payload.hitAndRunPolicy = policy
      let url = try writeBackupArchive(to: dir, payload: payload)
      let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
        archiveURL: url, password: "RestorePass#99", liveSnapshot: live)
      #expect(preview.safetyWeakenings.contains { $0.id == "weak:hitAndRun" })
    }
  }

  @Test("Interrupted commit rolls back both UserDefaults and RSS file consistently")
  func commitRollbackOnFault() throws {
    let dir = try makeTempDir("rollback")
    let (defaults, suite) = try makeIsolatedDefaults("rollback")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssFileURL = dir.appendingPathComponent("rss-feeds-v1.json")
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: rssFileURL
    )

    let originalFeed = RSSFeed(
      name: "Original Feed",
      redactedURLPreview: "https://original.example/rss"
    )
    try rssStore.saveFeeds([originalFeed])
    try rssStore.flush()

    let (live, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let incomingFeed = BackupRSSFeed(
      id: UUID(),
      name: "Incoming Feed",
      redactedURLPreview: "https://incoming.example/rss",
      pollIntervalMinutes: 15,
      isEnabled: true,
      rules: [],
      hadStoredFeedURL: true
    )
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
      rssFeeds: [incomingFeed],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: live
    )
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: []
    )

    struct CrashFault: Error {}
    let committer = SettingsRestoreCommitter()
    do {
      _ = try committer.commit(
        plan: plan,
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        rollbackDirectoryURL: dir.appendingPathComponent(".rollback"),
        beforeUserDefaultsWriteHook: { throw CrashFault() }
      )
      Issue.record("Expected injected CrashFault")
    } catch {
      // Expected.
    }

    let feedsAfterRollback = rssStore.loadFeeds()
    #expect(feedsAfterRollback.count == 1)
    #expect(feedsAfterRollback[0].name == "Original Feed")
  }

  @Test("Corrupt RestoreSafetyHoldState fails closed and blocks connections and automation")
  func corruptSafetyHoldFailsClosed() throws {
    let (defaults, suite) = try makeIsolatedDefaults("corrupt-hold")
    defer { defaults.removePersistentDomain(forName: suite) }

    defaults.set(Data("{corrupt".utf8), forKey: AppPersistenceKeys.restoreSafetyHold)
    let hold = RestoreSafetyHoldState.load(from: defaults)
    #expect(hold.holdAllAfterCorruptState == true)
    #expect(hold.hasAnyActiveHold == true)
    #expect(hold.isProfileHeld(UUID()) == true)
    #expect(hold.isRSSFeedHeld(UUID()) == true)
    #expect(hold.holdWatchFolder == true)
    #expect(hold.holdOutgoingNotifications == true)
  }

  @Test("Commit refuses to drop unmigrated legacy plaintext passwords")
  func commitRefusesLegacyPlaintextPasswords() throws {
    let dir = try makeTempDir("legacy-pwd")
    let (defaults, suite) = try makeIsolatedDefaults("legacy-pwd")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let legacyProfile: [[String: Any]] = [
      [
        "id": UUID().uuidString,
        "name": "Legacy",
        "host": "127.0.0.1",
        "port": 9091,
        "rpcPath": "/transmission/rpc",
        "useHTTPS": false,
        "username": "admin",
        "password": "SYNTHETIC_LEGACY_SECRET",
      ]
    ]
    defaults.set(
      try JSONSerialization.data(withJSONObject: legacyProfile),
      forKey: AppPersistenceKeys.profiles
    )

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: dir.appendingPathComponent("rss.json")
    )
    let (live, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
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
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: live
    )
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: []
    )

    let committer = SettingsRestoreCommitter()
    do {
      _ = try committer.commit(
        plan: plan,
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        rollbackDirectoryURL: dir.appendingPathComponent(".rollback")
      )
      Issue.record("Expected incompleteOrCorruptSource error for legacy plaintext password")
    } catch SettingsBackupError.incompleteOrCorruptSource {
      // Expected.
    }
  }

  @Test("Strict capture refuses missing identities and wrong preference types")
  func damagedSources() throws {
    let (defaults, suite) = try makeIsolatedDefaults("strict")
    defer { defaults.removePersistentDomain(forName: suite) }
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let feeds = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "feeds", credentialStore: creds)
    defaults.set(Data("[{}]".utf8), forKey: "feeds")
    if case .loaded = feeds.inspectPersistedFeedsReadOnly() {
      Issue.record("Incomplete RSS metadata treated as a valid subscription")
    }
    defaults.set("invalid", forKey: AppPersistenceKeys.profiles)
    #expect(throws: PurePTStoreError.self) { try store.inspectPersistedProfilesReadOnly() }
    defaults.removeObject(forKey: AppPersistenceKeys.profiles)
    var profile = ServerProfile.defaultLocal
    profile.rpcPath = "/rpc?token=SYNTHETIC_QUERY_TOKEN"
    try store.saveProfiles([profile])
    defaults.removeObject(forKey: "feeds")
    let watch = BackupWatchFolderSettings(discoveredDestinations: [
      profile.id: BackupDiscoveredDestination(
        engine: profile.engine, endpoint: profile.normalizedEndpointKey, path: "/downloads")
    ])
    defaults.set(try JSONEncoder().encode(watch), forKey: AppPersistenceKeys.watchFolderSettings)
    let (_, payload) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: store, rssFeedStore: feeds, userDefaults: defaults,
      pushSecretStore: nil, appVersion: "test")
    let encoded = try JSONEncoder().encode(payload)
    #expect(!String(decoding: encoded, as: UTF8.self).contains("SYNTHETIC_QUERY_TOKEN"))
    #expect(payload.serverProfiles.first?.rpcPath == "/rpc")
  }

  @Test("Corrupt RSS store fails closed during backup capture")
  func corruptRSSStoreAbortsCapture() throws {
    let dir = try makeTempDir("corrupt-rss")
    let (defaults, suite) = try makeIsolatedDefaults("corrupt-rss")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let rssFileURL = dir.appendingPathComponent("rss-feeds-v1.json")
    try Data("{bad json".utf8).write(to: rssFileURL)
    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: rssFileURL
    )

    do {
      _ = try SettingsBackupCaptureService.captureLiveSnapshot(
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        pushSecretStore: creds,
        appVersion: "2.5.0"
      )
      Issue.record("Expected incompleteOrCorruptSource error for corrupt RSS store")
    } catch SettingsBackupError.incompleteOrCorruptSource {
      // Expected.
    }
  }
}
