import Foundation
import Security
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
    #expect(changedPolicy.status == .conflicting)
    #expect(changedPolicy.availableChoices == [.keepLocal, .useBackup])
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
      again.restoredRSSFeedIDMap = imported.finalRestoredRSSFeedIDMap
      let restored = try resolve(again)
      #expect(restored.rssFeedIDRemap == imported.rssFeedIDRemap)
      #expect(restored.profileIDRemap == imported.profileIDRemap)
      #expect(restored.finalSelectedProfileID == imported.finalSelectedProfileID)
      #expect(restored.finalWatchFolder == imported.finalWatchFolder)
    }
    // Only one of two incoming feeds can claim the same local subscription via prior mapping.
    var twin = firstFeed
    twin.id = UUID()
    both.rssFeeds = [firstFeed, twin]
    both.credentialsRequiringReentry = both.rssFeeds.map {
      CredentialReentryItem(kind: .rssFeedURL, targetID: $0.id, displayName: $0.name)
    }
    let existingLocalID = UUID()
    replay.rssFeeds = [firstFeed.toRSSFeed(withID: existingLocalID)]
    replay.restoredRSSFeedIDMap = [:]
    let twinsURL = try writeBackupArchive(to: dir, payload: both)
    let unmappedTwins = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: twinsURL, password: "RestorePass#99", liveSnapshot: replay)
    let ambiguousTwins = unmappedTwins.diffItems.filter {
      $0.category == "rssFeed" && $0.status == .conflicting
    }
    #expect(ambiguousTwins.count == 2)
    #expect(ambiguousTwins.allSatisfy { $0.availableChoices == [.keepLocal, .keepBothRemapped] })

    replay.restoredRSSFeedIDMap = [firstFeed.id: existingLocalID]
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
    defaults.removeObject(forKey: AppPersistenceKeys.hitAndRunPolicy)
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

  @Test(
    "Distinct RSS accounts with identical redacted previews require choice and remap idempotently"
  )
  func distinctRSSAccountsWithIdenticalRedactedPreviews() throws {
    let dir = try makeTempDir("rss-distinct")
    let (defaults, suite) = try makeIsolatedDefaults("rss-distinct")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let localPasskey = "LOCAL_SECRET_PASSKEY_111"
    let remotePasskey = "REMOTE_SECRET_PASSKEY_222"
    let localRawURL = "https://tracker.example.org/rss.php?passkey=\(localPasskey)"
    let remoteRawURL = "https://tracker.example.org/rss.php?passkey=\(remotePasskey)"
    let localFeedID = UUID()
    let incomingFeedID = UUID()

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssFileURL = dir.appendingPathComponent("rss-feeds-v1.json")
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: rssFileURL
    )
    let localFeed = RSSFeed(
      id: localFeedID,
      name: "Shared Tracker",
      redactedURLPreview: localRawURL,
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: [],
      hasCompletedInitialBaseline: true
    )
    try rssStore.saveFeeds([localFeed])
    _ = try rssStore.saveFeedURL(localRawURL, for: localFeedID)
    try rssStore.flush()

    let incomingFeed = BackupRSSFeed(
      id: incomingFeedID,
      name: "Shared Tracker",
      redactedURLPreview: SensitiveTextRedactor.redactTrackerURL(remoteRawURL),
      pollIntervalMinutes: 30,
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
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .rssFeedURL, targetID: incomingFeedID, displayName: incomingFeed.name)
      ]
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)

    let (live, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: live
    )
    let diffID = "rss:\(incomingFeedID.uuidString)"
    let diffItem = try #require(preview.diffItems.first { $0.id == diffID })
    #expect(diffItem.status == .conflicting)
    #expect(diffItem.availableChoices == [.keepLocal, .keepBothRemapped])
    #expect(!diffItem.title.contains(localPasskey))
    #expect(!diffItem.title.contains(remotePasskey))
    #expect(!diffItem.detail.contains(localPasskey))
    #expect(!diffItem.detail.contains(remotePasskey))

    // Missing choice and in-place overwrite must both fail closed.
    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview, conflictChoices: [:], acknowledgedWeakeningIDs: []
      )
    }
    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview, conflictChoices: [diffID: .useBackup], acknowledgedWeakeningIDs: []
      )
    }

    // Keep Local leaves only the original account and does not record a permanent identity map.
    let keepLocalPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview, conflictChoices: [diffID: .keepLocal], acknowledgedWeakeningIDs: []
    )
    #expect(keepLocalPlan.finalRSSFeeds.map(\.id) == [localFeedID])
    #expect(keepLocalPlan.safetyHoldState.heldRSSFeedIDs.isEmpty)
    #expect(keepLocalPlan.safetyHoldState.credentialsRequiringReentry.isEmpty)
    #expect(keepLocalPlan.finalRestoredRSSFeedIDMap.isEmpty)

    // Keep Both creates a fresh held feed requiring URL re-entry and persists the remap.
    let keepBothPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview, conflictChoices: [diffID: .keepBothRemapped], acknowledgedWeakeningIDs: []
    )
    #expect(keepBothPlan.finalRSSFeeds.count == 2)
    let remappedID = try #require(keepBothPlan.rssFeedIDRemap[incomingFeedID])
    #expect(remappedID != localFeedID)
    #expect(remappedID != incomingFeedID)
    #expect(keepBothPlan.finalRestoredRSSFeedIDMap[incomingFeedID] == remappedID)
    #expect(keepBothPlan.safetyHoldState.heldRSSFeedIDs == [remappedID])
    #expect(
      keepBothPlan.safetyHoldState.credentialsRequiringReentry.contains(
        CredentialReentryItem(
          kind: .rssFeedURL, targetID: remappedID, displayName: incomingFeed.name)
      )
    )
    let addedFeed = try #require(keepBothPlan.finalRSSFeeds.first { $0.id == remappedID })
    #expect(addedFeed.hasCompletedInitialBaseline == false)

    // Commit and dismiss the safety hold banner; remap history must survive.
    let committer = SettingsRestoreCommitter()
    let rollbackDir = dir.appendingPathComponent("rollback")
    let committed = try committer.commit(
      plan: keepBothPlan,
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      rollbackDirectoryURL: rollbackDir
    )
    #expect(committed.rssFeedCount == 2)
    RestoreSafetyHoldState.inactive.save(to: defaults)

    // Reimporting the same archive after remap stays idempotent.
    let (afterCommit, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    #expect(afterCommit.restoredRSSFeedIDMap[incomingFeedID] == remappedID)
    let reimportPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: afterCommit
    )
    let reimportItem = try #require(reimportPreview.diffItems.first { $0.id == diffID })
    #expect(reimportItem.status == .matched)
    let reimportPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: reimportPreview, conflictChoices: [:], acknowledgedWeakeningIDs: []
    )
    #expect(reimportPlan.finalRSSFeeds.count == 2)
    #expect(reimportPlan.rssFeedIDRemap[incomingFeedID] == remappedID)
    #expect(reimportPlan.finalRestoredRSSFeedIDMap[incomingFeedID] == remappedID)
    #expect(reimportPlan.safetyHoldState.heldRSSFeedIDs.isEmpty)
    #expect(reimportPlan.safetyHoldState.credentialsRequiringReentry.isEmpty)

    // Modifying the remapped local feed surfaces as a conflict against that mapped feed.
    var renamedFeeds = rssStore.loadFeeds()
    if let index = renamedFeeds.firstIndex(where: { $0.id == remappedID }) {
      renamedFeeds[index].name = "Account 2"
    }
    try rssStore.saveFeeds(renamedFeeds)
    try rssStore.flush()
    let (afterRename, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let renamedPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: afterRename
    )
    let renamedItem = try #require(renamedPreview.diffItems.first { $0.id == diffID })
    #expect(renamedItem.status == .conflicting)
    #expect(renamedItem.availableChoices == [.keepLocal, .useBackup, .keepBothRemapped])
    #expect(renamedItem.detail.contains("Account 2"))
  }

  @Test("Corrupt restoredRSSFeedIDMap fails closed and failed commit rolls it back")
  func restoredRSSFeedIDMapRollbackAndCorruption() throws {
    let dir = try makeTempDir("rss-map-rollback")
    let (defaults, suite) = try makeIsolatedDefaults("rss-map-rollback")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: dir.appendingPathComponent("rss-feeds-v1.json")
    )
    let localID = UUID()
    let incomingID = UUID()
    let localFeed = RSSFeed(
      id: localID,
      name: "News",
      redactedURLPreview: "https://tracker.example.org/rss?passkey=<redacted>",
      pollIntervalMinutes: 60,
      isEnabled: true,
      rules: []
    )
    try rssStore.saveFeeds([localFeed])
    try rssStore.flush()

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
      rssFeeds: [
        BackupRSSFeed(
          id: incomingID,
          name: "News",
          redactedURLPreview: "https://tracker.example.org/rss?passkey=<redacted>",
          pollIntervalMinutes: 60,
          isEnabled: true,
          rules: [],
          hadStoredFeedURL: true
        )
      ],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let (snapshot, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: snapshot
    )
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: ["rss:\(incomingID.uuidString)": .keepBothRemapped],
      acknowledgedWeakeningIDs: []
    )

    struct InjectFailure: Error {}
    let committer = SettingsRestoreCommitter()
    do {
      _ = try committer.commit(
        plan: plan,
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        pushSecretStore: creds,
        rollbackDirectoryURL: dir.appendingPathComponent("rollback"),
        beforeUserDefaultsWriteHook: { throw InjectFailure() }
      )
      Issue.record("Expected injected commit failure")
    } catch is InjectFailure {
      // Expected.
    }
    #expect(defaults.object(forKey: AppPersistenceKeys.restoredRSSFeedIDMap) == nil)
    #expect(rssStore.loadFeeds().map(\.id) == [localID])

    // Corrupt mapping JSON and invalid UUID values must fail closed.
    defaults.set(
      Data("{\"not-a-uuid\":\"also-bad\"}".utf8), forKey: AppPersistenceKeys.restoredRSSFeedIDMap)
    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupCaptureService.captureLiveSnapshot(
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        pushSecretStore: creds,
        appVersion: "2.5.0"
      )
    }
    defaults.set(Data("{bad".utf8), forKey: AppPersistenceKeys.restoredRSSFeedIDMap)
    #expect(throws: SettingsBackupError.self) {
      _ = try SettingsBackupCaptureService.captureLiveSnapshot(
        profileStore: profileStore,
        rssFeedStore: rssStore,
        userDefaults: defaults,
        pushSecretStore: creds,
        appVersion: "2.5.0"
      )
    }
  }

  @Test("Ambiguous keepLocal cannot block prior-target reuse regardless of archive order")
  func ambiguousKeepLocalPreservesPriorReuseRegardlessOfOrder() throws {
    let dir = try makeTempDir("rss-order-reuse")
    defer {
      try? FileManager.default.removeItem(at: dir)
    }

    let firstID = UUID()
    let priorRemappedID = UUID()
    let ambiguousID = UUID()
    let redactedURL = "https://tracker.example.org/rss?passkey=<redacted>"

    let localOriginal = RSSFeed(
      id: firstID,
      name: "Local Only",
      redactedURLPreview: redactedURL,
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: []
    )
    let priorRemapped = RSSFeed(
      id: priorRemappedID,
      name: "Shared Feed",
      redactedURLPreview: redactedURL,
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: []
    )
    let incomingFirst = BackupRSSFeed(
      id: firstID,
      name: "Shared Feed",
      redactedURLPreview: redactedURL,
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: [],
      hadStoredFeedURL: true
    )
    let incomingAmbiguous = BackupRSSFeed(
      id: ambiguousID,
      name: "Shared Feed",
      redactedURLPreview: redactedURL,
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: [],
      hadStoredFeedURL: true
    )

    let live = LiveSettingsSnapshot(
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [localOriginal, priorRemapped],
      restoredRSSFeedIDMap: [firstID: priorRemappedID],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: PushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences()
    )

    let choices: [String: RestoreConflictChoice] = [
      "rss:\(firstID.uuidString)": .keepBothRemapped,
      "rss:\(ambiguousID.uuidString)": .keepLocal,
    ]
    for ordering in [[incomingAmbiguous, incomingFirst], [incomingFirst, incomingAmbiguous]] {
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
        rssFeeds: ordering,
        watchFolder: BackupWatchFolderSettings(),
        notifications: NotificationSettings(),
        pushNotifications: BackupPushNotificationSettings(),
        generalPreferences: BackupGeneralPreferences(),
        credentialsRequiringReentry: ordering.map {
          CredentialReentryItem(kind: .rssFeedURL, targetID: $0.id, displayName: $0.name)
        }
      )
      let archiveURL = try writeBackupArchive(to: dir, payload: payload)
      let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
        archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: live
      )
      let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: preview, conflictChoices: choices, acknowledgedWeakeningIDs: []
      )
      #expect(plan.finalRSSFeeds.count == 2)
      #expect(plan.rssFeedIDRemap[firstID] == priorRemappedID)
      #expect(plan.rssFeedIDRemap[ambiguousID] == priorRemappedID)
      #expect(plan.finalRestoredRSSFeedIDMap[firstID] == priorRemappedID)
      #expect(plan.finalRestoredRSSFeedIDMap[ambiguousID] == nil)
      #expect(plan.safetyHoldState.heldRSSFeedIDs.isEmpty)
      #expect(plan.safetyHoldState.credentialsRequiringReentry.isEmpty)
    }
  }

  @Test("Restored push channels are held on reused UUID, orphan, and disabled cases")
  func restoredPushChannelsHoldAndPrune() throws {
    let dir = try makeTempDir("push-channel-hold")
    let (defaults, suite) = try makeIsolatedDefaults("push-channel-hold")
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: suite)
    }

    let creds = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: creds,
      fileURL: nil
    )

    let sharedID = UUID()
    let siblingID = UUID()
    let disabledID = UUID()
    let backupShared = PushChannelConfig(
      id: sharedID,
      name: "Ops Backup",
      kind: .genericWebhook,
      isEnabled: true,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{\"msg\":\"backup\"}"
    )
    let localShared = PushChannelConfig(
      id: sharedID,
      name: "Ops Live",
      kind: .genericWebhook,
      isEnabled: true,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{\"msg\":\"live\"}"
    )
    let sibling = PushChannelConfig(
      id: siblingID,
      name: "Unchanged Sibling",
      kind: .genericWebhook,
      isEnabled: true
    )
    let disabledChannel = PushChannelConfig(
      id: disabledID,
      name: "Disabled Orphan",
      kind: .genericWebhook,
      isEnabled: false
    )

    let liveSettings = PushNotificationSettings(
      isEnabled: true,
      channels: [localShared, sibling]
    )
    defaults.set(
      try JSONEncoder().encode(liveSettings),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )
    let liveSecret = try #require(
      String(
        data: try JSONEncoder().encode(
          PushChannelSecrets(
            webhookURL: "https://recipient-b.example/hook/secret",
            webhookCustomHeaders: [PushWebhookHeader(name: "X-Auth", value: "token-b")]
          )),
        encoding: .utf8
      ))
    let orphanSecret = try #require(
      String(
        data: try JSONEncoder().encode(
          PushChannelSecrets(webhookURL: "https://orphan.example/hook/secret")),
        encoding: .utf8
      ))
    try creds.saveSecret(liveSecret, forKey: sharedID.uuidString)
    try creds.saveSecret(orphanSecret, forKey: disabledID.uuidString)

    // Intentionally leave channelIDsRequiringSecrets empty to verify hold does not rely on it.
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
        channels: [backupShared, sibling, disabledChannel],
        channelIDsRequiringSecrets: []
      ),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let (live, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: live
    )
    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    #expect(plan.safetyHoldState.heldPushChannelIDs == [sharedID, disabledID])
    #expect(!plan.safetyHoldState.isPushChannelHeld(siblingID))
    #expect(
      Set(
        plan.safetyHoldState.credentialsRequiringReentry
          .filter { $0.kind == .pushChannelSecret }
          .map(\.targetID)
      ) == [sharedID, disabledID]
    )

    let committer = SettingsRestoreCommitter()
    let rollbackDir = dir.appendingPathComponent("rollback")
    let committed = try committer.commit(
      plan: plan,
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      rollbackDirectoryURL: rollbackDir
    )
    #expect(committed.safetyHoldState.heldPushChannelIDs == [sharedID, disabledID])
    #expect(try creds.loadSecret(forKey: sharedID.uuidString) == liveSecret)
    #expect(try creds.loadSecret(forKey: disabledID.uuidString) == orphanSecret)

    // Repeat import matches and retains existing holds without duplicates.
    let (afterCommit, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let repeatPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: afterCommit
    )
    #expect(
      repeatPreview.diffItems.first { $0.id == "pushNotifications" }?.status == .matched
    )
    let repeatPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: repeatPreview, conflictChoices: [:], acknowledgedWeakeningIDs: []
    )
    let repeated = try committer.commit(
      plan: repeatPlan,
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      rollbackDirectoryURL: rollbackDir
    )
    #expect(repeated.safetyHoldState.heldPushChannelIDs == [sharedID, disabledID])
    #expect(
      repeated.safetyHoldState.credentialsRequiringReentry
        .filter { $0.kind == .pushChannelSecret }.count == 2
    )

    // Removing channels via restore prunes their stale hold entries.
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
    let emptyURL = try writeBackupArchive(
      to: dir.appendingPathComponent("empty-backup", isDirectory: true),
      payload: emptyPayload
    )
    let emptyPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: emptyURL, password: "RestorePass#99", liveSnapshot: afterCommit
    )
    let emptyPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: emptyPreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    let cleared = try committer.commit(
      plan: emptyPlan,
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      rollbackDirectoryURL: rollbackDir
    )
    #expect(cleared.safetyHoldState.heldPushChannelIDs.isEmpty)
    #expect(
      cleared.safetyHoldState.credentialsRequiringReentry
        .filter { $0.kind == .pushChannelSecret }.isEmpty
    )
    // Local Keychain items remain untouched.
    #expect(try creds.loadSecret(forKey: sharedID.uuidString) == liveSecret)

    // Re-introducing the channel later holds it again.
    let (afterEmpty, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssStore,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    let readdPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: afterEmpty
    )
    let readdPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: readdPreview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    #expect(
      readdPlan.safetyHoldState.heldPushChannelIDs == [sharedID, siblingID, disabledID]
    )
  }

  @Test("Legacy RestoreSafetyHoldState JSON decodes and destination summary redacts secrets")
  func legacySafetyHoldAndDestinationSummary() throws {
    let legacyJSON = """
      {
        "heldProfileIDs": [],
        "heldRSSFeedIDs": [],
        "holdWatchFolder": false,
        "holdOutgoingNotifications": true,
        "holdAllAfterCorruptState": false,
        "credentialsRequiringReentry": []
      }
      """
    let decoded = try JSONDecoder().decode(
      RestoreSafetyHoldState.self, from: Data(legacyJSON.utf8)
    )
    #expect(decoded.heldPushChannelIDs.isEmpty)
    #expect(decoded.holdOutgoingNotifications)
    #expect(!decoded.holdAllAfterCorruptState)

    let secrets = PushChannelSecrets(
      barkServerURL: "https://bark.example.com:8443/device-secret-key?token=abc",
      barkDeviceKey: "SUPER_SECRET_BARK",
      telegramBotToken: "123456:TG_SECRET",
      telegramChatID: "999999",
      ntfyServerURL: "https://ntfy.example.com/private-topic?auth=xyz",
      ntfyTopic: "private-topic",
      pushoverAppToken: "PO_APP_SECRET",
      pushoverUserKey: "PO_USER_SECRET",
      webhookURL: "https://hooks.example.com:9443/recipient-b/SECRET_PATH?passkey=SECRET_KEY",
      webhookCustomHeaders: [PushWebhookHeader(name: "Authorization", value: "Bearer SECRET_HDR")]
    )
    let webhookSummary = secrets.redactedDestinationSummary(for: .genericWebhook)
    #expect(webhookSummary.contains("https://hooks.example.com:9443"))
    #expect(webhookSummary.contains("1"))
    #expect(!webhookSummary.contains("SECRET_PATH"))
    #expect(!webhookSummary.contains("SECRET_KEY"))
    #expect(!webhookSummary.contains("SECRET_HDR"))
    #expect(!webhookSummary.contains("Authorization"))

    let barkSummary = secrets.redactedDestinationSummary(for: .bark)
    #expect(barkSummary == "https://bark.example.com:8443")
    #expect(!barkSummary.contains("SUPER_SECRET_BARK"))

    let ntfySummary = secrets.redactedDestinationSummary(for: .ntfy)
    #expect(ntfySummary == "https://ntfy.example.com")
    #expect(!ntfySummary.contains("private-topic"))

    #expect(!secrets.redactedDestinationSummary(for: .telegram).contains("TG_SECRET"))
    #expect(!secrets.redactedDestinationSummary(for: .pushover).contains("PO_APP_SECRET"))
  }

  @Test(
    "Push destination inspection validates provider/auth mode and requires re-entry when opaque")
  func pushDestinationInspectionValidationAndFingerprinting() throws {
    let channelID = UUID()
    let encoder = JSONEncoder()
    func rawJSON(_ value: PushChannelSecrets) throws -> String {
      let data = try encoder.encode(value)
      return try #require(String(data: data, encoding: .utf8))
    }

    // Two Telegram chat IDs produce the same opaque summary and require re-entry.
    let tgChatA = PushChannelSecrets(telegramBotToken: "111:TOKEN_A", telegramChatID: "100001")
    let tgChatB = PushChannelSecrets(telegramBotToken: "111:TOKEN_A", telegramChatID: "200002")
    let inspectA = try tgChatA.inspectDestination(
      channelID: channelID, kind: .telegram, rawSecretJSON: rawJSON(tgChatA)
    )
    let inspectB = try tgChatB.inspectDestination(
      channelID: channelID, kind: .telegram, rawSecretJSON: rawJSON(tgChatB)
    )
    #expect(inspectA.summary == inspectB.summary)
    #expect(!inspectA.canConfirmStoredDestination)
    #expect(!inspectB.canConfirmStoredDestination)
    #expect(inspectA.approvalFingerprint == nil)
    #expect(inspectB.approvalFingerprint == nil)
    #expect(!inspectA.summary.contains("TOKEN_A"))
    #expect(!inspectA.summary.contains("100001"))

    // Pushover is likewise opaque and requires fresh entry.
    let pushover = PushChannelSecrets(pushoverAppToken: "PO_TOK", pushoverUserKey: "PO_USR")
    let inspectPushover = try pushover.inspectDestination(
      channelID: channelID, kind: .pushover, rawSecretJSON: rawJSON(pushover)
    )
    #expect(!inspectPushover.canConfirmStoredDestination)
    #expect(inspectPushover.approvalFingerprint == nil)
    #expect(!inspectPushover.summary.contains("PO_TOK"))
    #expect(!inspectPushover.summary.contains("PO_USR"))

    // Provider mismatches fail closed with invalidConfiguration.
    let tgRaw = try rawJSON(tgChatA)
    for mismatchedKind in [PushProviderKind.bark, .ntfy, .pushover, .genericWebhook] {
      #expect(throws: PushDeliveryError.self) {
        try tgChatA.inspectDestination(
          channelID: channelID, kind: mismatchedKind, rawSecretJSON: tgRaw
        )
      }
    }

    // ntfy auth mode mismatches fail closed; valid auth modes still require re-entry.
    let ntfyBearer = PushChannelSecrets(
      ntfyServerURL: "https://ntfy.example.com",
      ntfyTopic: "alerts",
      ntfyPasswordOrToken: "secret-bearer"
    )
    let ntfyBearerRaw = try rawJSON(ntfyBearer)
    #expect(throws: PushDeliveryError.self) {
      try ntfyBearer.inspectDestination(
        channelID: channelID, kind: .ntfy, ntfyAuthMode: .basic, rawSecretJSON: ntfyBearerRaw
      )
    }
    let ntfyNoneInspect = try ntfyBearer.inspectDestination(
      channelID: channelID, kind: .ntfy, ntfyAuthMode: .none, rawSecretJSON: ntfyBearerRaw
    )
    let ntfyBearerInspect = try ntfyBearer.inspectDestination(
      channelID: channelID, kind: .ntfy, ntfyAuthMode: .bearer, rawSecretJSON: ntfyBearerRaw
    )
    #expect(!ntfyNoneInspect.canConfirmStoredDestination)
    #expect(!ntfyBearerInspect.canConfirmStoredDestination)
    #expect(ntfyNoneInspect.approvalFingerprint == nil)
    #expect(ntfyBearerInspect.approvalFingerprint == nil)
    let ntfyNoneFP = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: channelID, kind: .ntfy, ntfyAuthMode: .none, rawSecretJSON: ntfyBearerRaw
    )
    let ntfyBearerFP = PushChannelSecrets.destinationApprovalFingerprint(
      channelID: channelID, kind: .ntfy, ntfyAuthMode: .bearer, rawSecretJSON: ntfyBearerRaw
    )
    #expect(ntfyNoneFP != ntfyBearerFP)

    // Missing bearer token fails validation.
    let ntfyNoCreds = PushChannelSecrets(
      ntfyServerURL: "https://ntfy.example.com",
      ntfyTopic: "alerts"
    )
    #expect(throws: PushDeliveryError.self) {
      try ntfyNoCreds.inspectDestination(
        channelID: channelID, kind: .ntfy, ntfyAuthMode: .bearer,
        rawSecretJSON: rawJSON(ntfyNoCreds)
      )
    }

    // Default-server Bark device keys share an identical origin summary and require re-entry.
    let barkA = PushChannelSecrets(barkServerURL: "https://api.day.app", barkDeviceKey: "DEV_A")
    let barkB = PushChannelSecrets(barkServerURL: "https://api.day.app", barkDeviceKey: "DEV_B")
    let barkInspectA = try barkA.inspectDestination(
      channelID: channelID, kind: .bark, rawSecretJSON: rawJSON(barkA)
    )
    let barkInspectB = try barkB.inspectDestination(
      channelID: channelID, kind: .bark, rawSecretJSON: rawJSON(barkB)
    )
    #expect(barkInspectA.summary == barkInspectB.summary)
    #expect(!barkInspectA.canConfirmStoredDestination)
    #expect(!barkInspectB.canConfirmStoredDestination)
    #expect(barkInspectA.approvalFingerprint == nil)
    #expect(barkInspectB.approvalFingerprint == nil)
    #expect(!barkInspectA.summary.contains("DEV_A"))

    // Default-server ntfy topics share an identical origin summary and require re-entry.
    let ntfyA = PushChannelSecrets(ntfyServerURL: "https://ntfy.sh", ntfyTopic: "topic-a")
    let ntfyB = PushChannelSecrets(ntfyServerURL: "https://ntfy.sh", ntfyTopic: "topic-b")
    let ntfyInspectA = try ntfyA.inspectDestination(
      channelID: channelID, kind: .ntfy, rawSecretJSON: rawJSON(ntfyA)
    )
    let ntfyInspectB = try ntfyB.inspectDestination(
      channelID: channelID, kind: .ntfy, rawSecretJSON: rawJSON(ntfyB)
    )
    #expect(ntfyInspectA.summary == ntfyInspectB.summary)
    #expect(!ntfyInspectA.canConfirmStoredDestination)
    #expect(!ntfyInspectB.canConfirmStoredDestination)
    #expect(ntfyInspectA.approvalFingerprint == nil)
    #expect(ntfyInspectB.approvalFingerprint == nil)
    #expect(!ntfyInspectA.summary.contains("topic-a"))

    // Same-origin webhooks with different paths share an identical summary and require re-entry.
    let hookA = PushChannelSecrets(webhookURL: "https://hooks.example.com/hook-a")
    let hookB = PushChannelSecrets(webhookURL: "https://hooks.example.com/hook-b")
    let hookARaw = try rawJSON(hookA)
    let hookBRaw = try rawJSON(hookB)
    let hookInspectA = try hookA.inspectDestination(
      channelID: channelID, kind: .genericWebhook, rawSecretJSON: hookARaw
    )
    let hookInspectB = try hookB.inspectDestination(
      channelID: channelID, kind: .genericWebhook, rawSecretJSON: hookBRaw
    )
    #expect(hookInspectA.summary == hookInspectB.summary)
    #expect(!hookInspectA.canConfirmStoredDestination)
    #expect(!hookInspectB.canConfirmStoredDestination)
    #expect(hookInspectA.approvalFingerprint == nil)
    #expect(hookInspectB.approvalFingerprint == nil)
    #expect(
      PushChannelSecrets.destinationApprovalFingerprint(
        channelID: channelID, kind: .genericWebhook, ntfyAuthMode: .none, rawSecretJSON: hookARaw
      )
        != PushChannelSecrets.destinationApprovalFingerprint(
          channelID: channelID, kind: .genericWebhook, ntfyAuthMode: .none, rawSecretJSON: hookBRaw
        )
    )
  }

  @Test("Unchanged-metadata push channel in channelIDsRequiringSecrets is held on Use Backup")
  func unchangedMetadataSecretChannelHeldOnUseBackup() throws {
    let dir = try makeTempDir("push-secret-unchanged-meta")
    defer { try? FileManager.default.removeItem(at: dir) }

    let channelID = UUID()
    let sharedChannel = PushChannelConfig(
      id: channelID,
      name: "Shared Ops",
      kind: .genericWebhook,
      isEnabled: true,
      webhookPreset: .standard,
      webhookPayloadTemplate: "{\"title\":\"{{title}}\"}"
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
        channels: [sharedChannel],
        cooldownMinutes: 15
      ),
      generalPreferences: BackupGeneralPreferences(),
      pushChannelIDsWithSecrets: [channelID]
    )
    // Only cooldownMinutes differs, so pushNotifications is conflicting while channel metadata
    // matches identically. Because channelID is in channelIDsRequiringSecrets, Use Backup must
    // still hold it and list it in credentialsRequiringReentry.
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
        channels: [sharedChannel],
        cooldownMinutes: 5,
        channelIDsRequiringSecrets: [channelID]
      ),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: [
        CredentialReentryItem(
          kind: .pushChannelSecret, targetID: channelID, displayName: sharedChannel.name)
      ]
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: payload)
    let preview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: live
    )
    #expect(preview.diffItems.first { $0.id == "pushNotifications" }?.status == .conflicting)

    let plan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: preview,
      conflictChoices: ["pushNotifications": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    #expect(plan.safetyHoldState.isPushChannelHeld(channelID))
    #expect(
      plan.safetyHoldState.credentialsRequiringReentry.contains {
        $0.kind == .pushChannelSecret && $0.targetID == channelID
      }
    )
  }

  @Test("Zero-profile restore holds synthetic fallback only when no saved server exists")
  func zeroProfileRestoreFallbackHold() throws {
    let dir = try makeTempDir("zero-profile-fallback-hold")
    defer { try? FileManager.default.removeItem(at: dir) }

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
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(pollingInterval: 5),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: emptyPayload)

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
      generalPreferences: BackupGeneralPreferences(pollingInterval: 2)
    )
    let cleanPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: emptyLive
    )
    let cleanPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: cleanPreview,
      conflictChoices: ["generalPreferences": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    #expect(cleanPlan.finalProfiles.isEmpty)
    #expect(cleanPlan.safetyHoldState.isProfileHeld(ServerProfile.defaultLocal.id))

    let reviewedLocal = ServerProfile.defaultLocal
    let existingLive = LiveSettingsSnapshot(
      serverProfiles: [reviewedLocal],
      selectedProfileID: reviewedLocal.id,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(),
      pushNotifications: PushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(pollingInterval: 2)
    )
    let existingPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: existingLive
    )
    let existingPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: existingPreview,
      conflictChoices: ["generalPreferences": .useBackup],
      acknowledgedWeakeningIDs: []
    )
    #expect(existingPlan.finalProfiles == [reviewedLocal])
    #expect(!existingPlan.safetyHoldState.isProfileHeld(reviewedLocal.id))
  }

  private final class SelectiveThrowingCredentialStore: CredentialStoring, PushSecretStoring,
    @unchecked Sendable
  {
    private let lock = NSLock()
    private let base = InMemoryCredentialStore()
    private let deniedProfileIDs: Set<UUID>
    private let deniedSecretKeys: Set<String>

    init(deniedProfileIDs: Set<UUID>, deniedSecretKeys: Set<String>) {
      self.deniedProfileIDs = deniedProfileIDs
      self.deniedSecretKeys = deniedSecretKeys
    }

    func loadPassword(for profileID: UUID) throws -> String? {
      if lock.withLock({ deniedProfileIDs.contains(profileID) }) {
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
      if lock.withLock({ deniedSecretKeys.contains(key) }) {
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

  @Test("Denied Keychain entries remain distinct and survive restore, ID remaps, and dedup")
  func deniedKeychainEntriesRemainDistinctAndSurviveRestore() throws {
    let dir = try makeTempDir("denied-keychain-reentry")
    let (srcDefaults, srcSuite) = try makeIsolatedDefaults("denied-keychain-src")
    let (cleanDefaults, cleanSuite) = try makeIsolatedDefaults("denied-keychain-clean")
    let (conflictDefaults, conflictSuite) = try makeIsolatedDefaults("denied-keychain-conflict")
    defer {
      try? FileManager.default.removeItem(at: dir)
      srcDefaults.removePersistentDomain(forName: srcSuite)
      cleanDefaults.removePersistentDomain(forName: cleanSuite)
      conflictDefaults.removePersistentDomain(forName: conflictSuite)
    }

    let deniedServer = ServerProfile(
      id: UUID(),
      name: "Denied Server",
      host: "denied.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "alice",
      password: ""
    )
    let absentServer = ServerProfile(
      id: UUID(),
      name: "Absent Server",
      host: "absent.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: ""
    )
    let presentServer = ServerProfile(
      id: UUID(),
      name: "Present Server",
      host: "present.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "bob",
      password: ""
    )
    let queryServer = ServerProfile(
      id: UUID(),
      name: "Query Server",
      host: "query.example.invalid",
      port: 9091,
      rpcPath: "/transmission/rpc?token=secret",
      useHTTPS: true,
      username: "carol",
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
    let presentChannel = PushChannelConfig(
      id: UUID(),
      name: "Present Push",
      kind: .genericWebhook,
      isEnabled: true
    )

    let throwingCreds = SelectiveThrowingCredentialStore(
      deniedProfileIDs: [deniedServer.id, queryServer.id],
      deniedSecretKeys: [deniedChannel.id.uuidString]
    )
    try throwingCreds.savePassword("secret-pass", for: presentServer.id)
    try throwingCreds.saveSecret(
      "{\"webhookURL\":\"https://present.example.invalid/hook\"}",
      forKey: presentChannel.id.uuidString
    )

    let srcProfileStore = PurePTStore(userDefaults: srcDefaults, credentialStore: throwingCreds)
    let srcRSSStore = RSSFeedStore(
      userDefaults: srcDefaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: throwingCreds,
      fileURL: nil
    )
    try srcProfileStore.saveProfiles([deniedServer, absentServer, presentServer, queryServer])
    srcProfileStore.setSelectedProfileID(deniedServer.id)
    let srcPush = PushNotificationSettings(
      isEnabled: true,
      channels: [deniedChannel, absentChannel, presentChannel],
      cooldownMinutes: 5
    )
    srcDefaults.set(
      try JSONEncoder().encode(srcPush),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )

    let (srcSnapshot, capturedPayload) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: srcProfileStore,
      rssFeedStore: srcRSSStore,
      userDefaults: srcDefaults,
      pushSecretStore: throwingCreds,
      appVersion: "2.5.0"
    )
    #expect(srcSnapshot.hadDeniedKeychainAccess)

    // Denied reads stay distinct from both confirmed presence and confirmed absence.
    let capturedProfiles = Dictionary(
      uniqueKeysWithValues: capturedPayload.serverProfiles.map { ($0.id, $0) }
    )
    #expect(capturedProfiles[deniedServer.id]?.hadStoredCredential == false)
    #expect(capturedProfiles[absentServer.id]?.hadStoredCredential == false)
    #expect(capturedProfiles[presentServer.id]?.hadStoredCredential == true)
    #expect(capturedProfiles[queryServer.id]?.hadStoredCredential == true)
    #expect(capturedPayload.pushNotifications.channelIDsRequiringSecrets == [presentChannel.id])

    let capturedServerReentry = capturedPayload.credentialsRequiringReentry.filter {
      $0.kind == .serverPassword
    }
    let capturedPushReentry = capturedPayload.credentialsRequiringReentry.filter {
      $0.kind == .pushChannelSecret
    }
    #expect(
      Set(capturedServerReentry.map(\.targetID))
        == [deniedServer.id, presentServer.id, queryServer.id]
    )
    #expect(capturedServerReentry.count == 3)
    #expect(
      Set(capturedPushReentry.map(\.targetID))
        == [deniedChannel.id, presentChannel.id]
    )
    #expect(capturedPushReentry.count == 2)

    let archiveURL = try writeBackupArchive(to: dir, payload: capturedPayload)

    // 1. Clean restore retains denied-read entries and excludes confirmed-absent server.
    let cleanCreds = InMemoryCredentialStore()
    let cleanProfileStore = PurePTStore(userDefaults: cleanDefaults, credentialStore: cleanCreds)
    let cleanRSSStore = RSSFeedStore(
      userDefaults: cleanDefaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: cleanCreds,
      fileURL: nil
    )
    let (cleanLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: cleanProfileStore,
      rssFeedStore: cleanRSSStore,
      userDefaults: cleanDefaults,
      pushSecretStore: cleanCreds,
      appVersion: "2.5.0"
    )
    let cleanPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: cleanLive
    )
    let cleanPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: cleanPreview, conflictChoices: [:], acknowledgedWeakeningIDs: []
    )
    #expect(
      Set(
        cleanPlan.safetyHoldState.credentialsRequiringReentry
          .filter { $0.kind == .serverPassword }
          .map(\.targetID)
      ) == [deniedServer.id, presentServer.id, queryServer.id]
    )
    let cleanCommitted = try SettingsRestoreCommitter().commit(
      plan: cleanPlan,
      profileStore: cleanProfileStore,
      rssFeedStore: cleanRSSStore,
      userDefaults: cleanDefaults,
      pushSecretStore: cleanCreds,
      rollbackDirectoryURL: dir.appendingPathComponent("clean-rollback")
    )
    let cleanReloaded = RestoreSafetyHoldState.load(from: cleanDefaults)
    #expect(
      cleanReloaded.credentialsRequiringReentry
        == cleanCommitted.safetyHoldState.credentialsRequiringReentry
    )
    #expect(
      cleanReloaded.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == deniedServer.id
      }
    )
    #expect(
      !cleanReloaded.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == absentServer.id
      }
    )
    #expect(
      cleanReloaded.credentialsRequiringReentry.contains {
        $0.kind == .pushChannelSecret && $0.targetID == deniedChannel.id
      }
    )

    // 2. Reserved-ID clean restore remaps denied-read server entry to the fresh UUID.
    let reservedPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: cleanPreview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: [],
      reservedProfileIDs: [deniedServer.id]
    )
    let reservedRemappedID = try #require(reservedPlan.profileIDRemap[deniedServer.id])
    #expect(reservedRemappedID != deniedServer.id)
    #expect(
      reservedPlan.safetyHoldState.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == reservedRemappedID
      }
    )
    #expect(
      !reservedPlan.safetyHoldState.credentialsRequiringReentry.contains {
        $0.kind == .serverPassword && $0.targetID == deniedServer.id
      }
    )

    // 3. Keep Both remaps denied-read server entry; Use Backup holds unchanged-metadata
    // denied push channel while leaving confirmed-absent unchanged push channel unheld.
    let conflictCreds = InMemoryCredentialStore()
    let conflictProfileStore = PurePTStore(
      userDefaults: conflictDefaults, credentialStore: conflictCreds
    )
    let conflictRSSStore = RSSFeedStore(
      userDefaults: conflictDefaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: conflictCreds,
      fileURL: nil
    )
    var localDenied = deniedServer
    localDenied.name = "Local Denied"
    var localAbsent = absentServer
    localAbsent.name = "Local Absent"
    try conflictProfileStore.saveProfiles([localDenied, localAbsent])
    conflictProfileStore.setSelectedProfileID(localDenied.id)
    let localPush = PushNotificationSettings(
      isEnabled: true,
      channels: [deniedChannel, absentChannel, presentChannel],
      cooldownMinutes: 15
    )
    conflictDefaults.set(
      try JSONEncoder().encode(localPush),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )
    let (conflictLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: conflictProfileStore,
      rssFeedStore: conflictRSSStore,
      userDefaults: conflictDefaults,
      pushSecretStore: conflictCreds,
      appVersion: "2.5.0"
    )
    let conflictPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL, password: "RestorePass#99", liveSnapshot: conflictLive
    )
    let conflictPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: conflictPreview,
      conflictChoices: [
        "profile:\(deniedServer.id.uuidString)": .keepBothRemapped,
        "profile:\(absentServer.id.uuidString)": .keepBothRemapped,
        "pushNotifications": .useBackup,
      ],
      acknowledgedWeakeningIDs: []
    )
    let remappedDeniedID = try #require(conflictPlan.profileIDRemap[deniedServer.id])
    let remappedAbsentID = try #require(conflictPlan.profileIDRemap[absentServer.id])
    #expect(remappedDeniedID != deniedServer.id)
    #expect(remappedAbsentID != absentServer.id)
    #expect(
      Set(
        conflictPlan.safetyHoldState.credentialsRequiringReentry
          .filter { $0.kind == .serverPassword }
          .map(\.targetID)
      ) == [remappedDeniedID, presentServer.id, queryServer.id]
    )
    #expect(
      conflictPlan.safetyHoldState.heldPushChannelIDs == [deniedChannel.id, presentChannel.id])
    #expect(
      Set(
        conflictPlan.safetyHoldState.credentialsRequiringReentry
          .filter { $0.kind == .pushChannelSecret }
          .map(\.targetID)
      ) == [deniedChannel.id, presentChannel.id]
    )

    // 4. Duplicate re-entry records in a payload are deduplicated across preview and hold.
    var dupPayload = capturedPayload
    dupPayload.credentialsRequiringReentry += capturedPayload.credentialsRequiringReentry
    let dupURL = try writeBackupArchive(
      to: dir.appendingPathComponent("dup-backup", isDirectory: true),
      payload: dupPayload
    )
    let dupPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: dupURL, password: "RestorePass#99", liveSnapshot: cleanLive
    )
    #expect(
      dupPreview.credentialsRequiringReentry.count
        == Set(dupPreview.credentialsRequiringReentry.map(\.id)).count
    )
    let dupPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: dupPreview, conflictChoices: [:], acknowledgedWeakeningIDs: []
    )
    #expect(
      dupPlan.safetyHoldState.credentialsRequiringReentry.count
        == Set(dupPlan.safetyHoldState.credentialsRequiringReentry.map(\.id)).count
    )
  }

  @Test("Empty server list preserves choices for configured watch folder and push channels")
  func emptyServerListDetectsPerSectionConflictsAndKeepLocalPreservesBoth() throws {
    let dir = try makeTempDir("per-section-conflict")
    defer { try? FileManager.default.removeItem(at: dir) }

    let localChannel = PushChannelConfig(
      id: UUID(),
      name: "Local Alerts",
      kind: .genericWebhook,
      isEnabled: true
    )
    let localWatch = BackupWatchFolderSettings(
      isEnabled: true,
      folderPath: "/tmp/local-watch",
      importMode: "autoAdd",
      autoAddDownloadDir: "/tmp/local-downloads",
      autoAddPaused: true
    )
    let localPush = PushNotificationSettings(
      isEnabled: true,
      channels: [localChannel],
      cooldownMinutes: 10
    )

    let emptyArchivePayload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: false,
      rssFeeds: [],
      watchFolder: BackupWatchFolderSettings(),
      notifications: NotificationSettings(isEnabled: true),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(pollingInterval: 5),
      credentialsRequiringReentry: []
    )
    let archiveURL = try writeBackupArchive(to: dir, payload: emptyArchivePayload)

    // 1. Direct snapshot without persistedSectionIDs still detects non-default sections.
    let directLive = LiveSettingsSnapshot(
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: true,
      rssFeeds: [],
      watchFolder: localWatch,
      notifications: NotificationSettings(),
      pushNotifications: localPush,
      generalPreferences: BackupGeneralPreferences()
    )
    let directPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: directLive
    )
    let watchDiff = try #require(directPreview.diffItems.first { $0.id == "watchFolder" })
    let pushDiff = try #require(directPreview.diffItems.first { $0.id == "pushNotifications" })
    #expect(watchDiff.status == .conflicting)
    #expect(watchDiff.availableChoices == [.keepLocal, .useBackup])
    #expect(pushDiff.status == .conflicting)
    #expect(pushDiff.availableChoices == [.keepLocal, .useBackup])
    #expect(directPreview.diffItems.first { $0.id == "notifications" }?.status == .new)
    #expect(directPreview.diffItems.first { $0.id == "generalPreferences" }?.status == .new)

    do {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: directPreview,
        conflictChoices: [:],
        acknowledgedWeakeningIDs: ["weak:confirmBeforeDelete"]
      )
      Issue.record("Expected unresolvedConflicts for watchFolder and pushNotifications")
    } catch SettingsBackupError.unresolvedConflicts(let ids) {
      #expect(Set(ids) == ["watchFolder", "pushNotifications"])
    }

    let directPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: directPreview,
      conflictChoices: [
        "watchFolder": .keepLocal,
        "pushNotifications": .keepLocal,
      ],
      acknowledgedWeakeningIDs: ["weak:confirmBeforeDelete"]
    )
    #expect(directPlan.finalWatchFolder == localWatch)
    #expect(directPlan.finalPushNotifications == localPush)
    #expect(directPlan.safetyHoldState.holdWatchFolder == false)
    #expect(directPlan.safetyHoldState.heldPushChannelIDs.isEmpty)

    // 2. Clean-install capture (empty UserDefaults) keeps differing sections classified as new.
    let (cleanDefaults, cleanSuite) = try makeIsolatedDefaults("per-section-clean")
    defer { cleanDefaults.removePersistentDomain(forName: cleanSuite) }
    let cleanCreds = InMemoryCredentialStore()
    let cleanStore = PurePTStore(userDefaults: cleanDefaults, credentialStore: cleanCreds)
    let cleanRSS = RSSFeedStore(
      userDefaults: cleanDefaults, userDefaultsKey: "feeds", credentialStore: cleanCreds
    )
    let (cleanLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: cleanStore,
      rssFeedStore: cleanRSS,
      userDefaults: cleanDefaults,
      pushSecretStore: cleanCreds,
      appVersion: "2.5.0"
    )
    #expect(cleanLive.serverProfiles.isEmpty)
    #expect(cleanLive.persistedSectionIDs == [])
    let cleanPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: cleanLive
    )
    #expect(cleanPreview.diffItems.first { $0.id == "notifications" }?.status == .new)
    #expect(cleanPreview.diffItems.first { $0.id == "generalPreferences" }?.status == .new)
    #expect(cleanPreview.diffItems.first { $0.id == "policy:confirmBeforeDelete" }?.status == .new)
    let cleanPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: cleanPreview,
      conflictChoices: [:],
      acknowledgedWeakeningIDs: ["weak:confirmBeforeDelete"]
    )
    #expect(cleanPlan.finalNotifications == NotificationSettings(isEnabled: true))
    #expect(cleanPlan.finalGeneralPreferences.pollingInterval == 5)

    // 3. Captured snapshot with no servers treats persisted sections as conflicts (even default
    // values), keeps untouched sections new, and updates stateFingerprint on persistence changes.
    let (defaults, suite) = try makeIsolatedDefaults("per-section-captured")
    defer { defaults.removePersistentDomain(forName: suite) }
    let creds = InMemoryCredentialStore()
    let store = PurePTStore(userDefaults: defaults, credentialStore: creds)
    let rss = RSSFeedStore(
      userDefaults: defaults, userDefaultsKey: "feeds", credentialStore: creds
    )
    defaults.set(
      try JSONEncoder().encode(localWatch), forKey: AppPersistenceKeys.watchFolderSettings)
    defaults.set(
      try JSONEncoder().encode(localPush),
      forKey: AppPersistenceKeys.pushNotificationSettings
    )
    defaults.set(true, forKey: AppPersistenceKeys.confirmBeforeDelete)

    let (capturedLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: store,
      rssFeedStore: rss,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    #expect(capturedLive.serverProfiles.isEmpty)
    #expect(
      capturedLive.persistedSectionIDs
        == ["watchFolder", "pushNotifications", "policy:confirmBeforeDelete"]
    )

    let capturedPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: archiveURL,
      password: "RestorePass#99",
      liveSnapshot: capturedLive
    )
    #expect(capturedPreview.diffItems.first { $0.id == "watchFolder" }?.status == .conflicting)
    #expect(
      capturedPreview.diffItems.first { $0.id == "pushNotifications" }?.status == .conflicting
    )
    #expect(
      capturedPreview.diffItems.first { $0.id == "policy:confirmBeforeDelete" }?.status
        == .conflicting
    )
    #expect(capturedPreview.diffItems.first { $0.id == "notifications" }?.status == .new)
    #expect(capturedPreview.diffItems.first { $0.id == "generalPreferences" }?.status == .new)

    do {
      _ = try SettingsBackupRestoreEngine.resolveRestorePlan(
        preview: capturedPreview,
        conflictChoices: [:],
        acknowledgedWeakeningIDs: []
      )
      Issue.record("Expected unresolvedConflicts for persisted sections")
    } catch SettingsBackupError.unresolvedConflicts(let ids) {
      #expect(Set(ids) == ["watchFolder", "pushNotifications", "policy:confirmBeforeDelete"])
    }

    let capturedPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: capturedPreview,
      conflictChoices: [
        "watchFolder": .keepLocal,
        "pushNotifications": .keepLocal,
        "policy:confirmBeforeDelete": .keepLocal,
      ],
      acknowledgedWeakeningIDs: []
    )
    #expect(capturedPlan.finalWatchFolder == localWatch)
    #expect(capturedPlan.finalPushNotifications == localPush)
    #expect(capturedPlan.finalConfirmBeforeDelete == true)
    #expect(capturedPlan.safetyHoldState.holdWatchFolder == false)
    #expect(capturedPlan.safetyHoldState.heldPushChannelIDs.isEmpty)

    // Persisting an absent section with its default value must invalidate the prior fingerprint.
    defaults.set(
      try JSONEncoder().encode(NotificationSettings()),
      forKey: AppPersistenceKeys.notificationSettings
    )
    let (afterPersistDefault, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: store,
      rssFeedStore: rss,
      userDefaults: defaults,
      pushSecretStore: creds,
      appVersion: "2.5.0"
    )
    #expect(afterPersistDefault.notifications == capturedLive.notifications)
    #expect(afterPersistDefault.stateFingerprint != capturedLive.stateFingerprint)

    // 4. Existing installations with saved servers keep unpersisted defaults as conflicts.
    let (existingDefaults, existingSuite) = try makeIsolatedDefaults("per-section-existing")
    defer { existingDefaults.removePersistentDomain(forName: existingSuite) }
    let existingCreds = InMemoryCredentialStore()
    let existingStore = PurePTStore(userDefaults: existingDefaults, credentialStore: existingCreds)
    let existingRSS = RSSFeedStore(
      userDefaults: existingDefaults,
      userDefaultsKey: "feeds",
      credentialStore: existingCreds
    )
    let savedServer = ServerProfile(name: "Existing NAS", host: "nas.lan", port: 9091)
    try existingStore.saveProfiles([savedServer])
    let (existingLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: existingStore,
      rssFeedStore: existingRSS,
      userDefaults: existingDefaults,
      pushSecretStore: existingCreds,
      appVersion: "2.5.0"
    )
    #expect(existingLive.serverProfiles == [savedServer])
    #expect(existingLive.persistedSectionIDs == [])

    let weakeningPayload = SettingsBackupPayload(
      capturedAt: Date(),
      appVersion: "2.5.0",
      serverProfiles: [],
      selectedProfileID: nil,
      ptSafeModeEnabled: false,
      hitAndRunPolicy: HitAndRunPolicy(),
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(),
      reclaimCriteria: ReclaimCriteria(),
      confirmBeforeDelete: false,
      rssFeeds: [],
      watchFolder: localWatch,
      notifications: NotificationSettings(),
      pushNotifications: BackupPushNotificationSettings(),
      generalPreferences: BackupGeneralPreferences(),
      credentialsRequiringReentry: []
    )
    let weakeningURL = try writeBackupArchive(
      to: dir.appendingPathComponent("weakening-backup", isDirectory: true),
      payload: weakeningPayload
    )
    let existingPreview = try SettingsBackupRestoreEngine.buildRestorePreview(
      archiveURL: weakeningURL,
      password: "RestorePass#99",
      liveSnapshot: existingLive
    )
    for id in ["policy:ptSafeMode", "policy:confirmBeforeDelete", "watchFolder"] {
      let item = try #require(existingPreview.diffItems.first { $0.id == id })
      #expect(item.status == .conflicting)
      #expect(item.availableChoices == [.keepLocal, .useBackup])
    }
    let existingPlan = try SettingsBackupRestoreEngine.resolveRestorePlan(
      preview: existingPreview,
      conflictChoices: [
        "policy:ptSafeMode": .keepLocal,
        "policy:confirmBeforeDelete": .keepLocal,
        "watchFolder": .keepLocal,
      ],
      acknowledgedWeakeningIDs: []
    )
    #expect(existingPlan.finalPTSafeModeEnabled == true)
    #expect(existingPlan.finalConfirmBeforeDelete == true)
    #expect(existingPlan.finalWatchFolder == BackupWatchFolderSettings())
    #expect(existingPlan.safetyHoldState.holdWatchFolder == false)
  }

  @Test("Pending RSS URL re-entry keeps feed held even when heldRSSFeedIDs is empty")
  func pendingRSSURLReentryFailsClosed() {
    let feedA = UUID()
    let feedB = UUID()
    let hold = RestoreSafetyHoldState(
      credentialsRequiringReentry: [
        CredentialReentryItem(kind: .rssFeedURL, targetID: feedA, displayName: "Tracker A")
      ]
    )
    #expect(hold.hasPendingRSSFeedURLReentry(feedA))
    #expect(!hold.hasPendingRSSFeedURLReentry(feedB))
    #expect(hold.pendingRSSFeedURLReentryIDs == [feedA])
    #expect(hold.isRSSFeedHeld(feedA))
    #expect(!hold.isRSSFeedHeld(feedB))
    #expect(hold.hasAnyActiveHold)
  }

  @Test("RSS URLChange tracks whether it writes a feed URL versus deleting it")
  func rssURLChangeTracksWriteFlag() {
    let replacement = RSSFeedStore.URLChange(
      replacement: "https://tracker.example/rss.php?passkey=SECRET"
    )
    let deletion = RSSFeedStore.URLChange(replacement: nil)
    #expect(replacement.writesFeedURL)
    #expect(!deletion.writesFeedURL)
  }
}
