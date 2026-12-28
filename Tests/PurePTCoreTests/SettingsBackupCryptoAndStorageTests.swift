import Foundation
import Testing

@testable import PurePTCore

@Suite("SettingsBackupCryptoAndStorageTests")
struct SettingsBackupCryptoAndStorageTests {
  private static let testIterations = EncryptedArchiveContainer.minimumPBKDF2Iterations

  private func makeTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-backup-test-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func makeSamplePayload() -> SettingsBackupPayload {
    let profileID = UUID()
    let feedID = UUID()
    let channelID = UUID()
    let mappingID = UUID()
    let profile = BackupServerProfile(
      id: profileID,
      name: "NAS Main",
      host: "nas.example.local",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: true,
      username: "admin",
      downloadDirPresets: ["/data/movies", "/data/tv"],
      remotePathMappings: [
        RemotePathMapping(id: mappingID, remotePrefix: "/data", localMountPrefix: "/Volumes/NAS")
      ],
      fleetMonitoringEnabled: true,
      engine: .transmission,
      hadStoredCredential: true
    )
    let feed = BackupRSSFeed(
      id: feedID,
      name: "HD Feed",
      redactedURLPreview: "https://tracker.example/rss.php?passkey=SYNTHETIC_SECRET_PASSKEY",
      pollIntervalMinutes: 30,
      isEnabled: true,
      rules: [
        RSSFilterRule(
          name: "4K Movies",
          isEnabled: true,
          matchMode: .keywords,
          includePattern: "2160p",
          excludePattern: "CAM",
          caseSensitive: false,
          minSizeBytes: 1_000_000_000,
          maxSizeBytes: 50_000_000_000,
          downloadDir: "/data/movies",
          labels: ["4k"],
          addPaused: true
        )
      ],
      hadStoredFeedURL: true
    )
    let channel = PushChannelConfig(
      id: channelID,
      name: "Bark Alert",
      kind: .bark,
      isEnabled: true
    )
    let push = BackupPushNotificationSettings(
      isEnabled: true,
      channels: [channel],
      triggers: PushEventTriggers(),
      cooldownMinutes: 10,
      channelIDsRequiringSecrets: [channelID]
    )
    let watch = BackupWatchFolderSettings(
      isEnabled: true,
      folderPath: "/Users/alice/Downloads/watch",
      importMode: "autoAdd",
      autoAddDownloadDir: "/data/movies",
      autoAddPaused: true,
      moveToTrashAfterImport: false,
      discoveredDestinations: [
        profileID: BackupDiscoveredDestination(
          engine: .transmission,
          endpoint: profile.normalizedEndpointKey,
          path: "/data/discovered"
        )
      ]
    )
    let general = BackupGeneralPreferences(
      languageMode: "zh-Hans",
      appearanceMode: "dark",
      pollingInterval: 2.0,
      fleetPollingInterval: 30.0,
      pausePollingInBackground: true,
      menuBarDisplayMode: "compactStacked",
      isSidebarSparklineExpanded: false,
      isSidebarTrackersExpanded: true,
      isSidebarLabelsExpanded: false,
      torrentViewMode: "table",
      cardDensity: "compact",
      dockBadgeMode: "countOnly",
      autoCheckForUpdates: false,
      updateCheckFrequency: "weekly"
    )
    let siteDefaults = [
      BackupSiteDefaultEntry(id: "site-1", key: "defaultCategory", value: "hd")
    ]
    let hnR = HitAndRunPolicy(
      isEnabled: true,
      defaultRule: HitAndRunRule(
        isEnabled: true,
        minimumSeedHours: 96,
        targetRatio: 1.5,
        conditionMode: .both
      ),
      privateTorrentsOnly: true,
      confirmBeforePausingProtected: true,
      trackerOverrides: [
        TrackerHitAndRunOverride(
          trackerHost: "tracker.example",
          rule: HitAndRunRule(
            isEnabled: true,
            minimumSeedHours: 120,
            targetRatio: 2.0,
            conditionMode: .either
          )
        )
      ],
      allowExternalPauseOfProtected: false
    )
    return SettingsBackupPayload(
      capturedAt: Date(timeIntervalSince1970: 1_735_000_000),
      appVersion: "2.5.0",
      serverProfiles: [profile],
      selectedProfileID: profileID,
      ptSafeModeEnabled: true,
      hitAndRunPolicy: hnR,
      trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy(isEnabled: true),
      reclaimCriteria: ReclaimCriteria(minInactiveDays: 45),
      confirmBeforeDelete: true,
      rssFeeds: [feed],
      watchFolder: watch,
      notifications: NotificationSettings(isEnabled: true),
      pushNotifications: push,
      generalPreferences: general,
      siteDefaults: siteDefaults,
      credentialsRequiringReentry: [
        CredentialReentryItem(kind: .serverPassword, targetID: profileID, displayName: "NAS Main")
      ]
    )
  }

  @Test("Reject broken archive references and unknown watch modes")
  func validateReferences() throws {
    var payload = makeSamplePayload()
    payload.serverProfiles = []
    #expect(throws: SettingsBackupError.self) {
      try SettingsBackupRestoreEngine.validatePayload(payload)
    }
    payload = makeSamplePayload()
    payload.watchFolder.importMode = "unsupported"
    #expect(throws: SettingsBackupError.self) {
      try SettingsBackupRestoreEngine.validatePayload(payload)
    }
  }

  @Test("Container seals, opens, and rejects wrong password, tampering, version, and type")
  func containerCryptoAndValidation() throws {
    let plaintext = Data("{\"hello\":\"world\"}".utf8)
    let sealed = try EncryptedArchiveContainer.seal(
      plaintext: plaintext,
      password: "StrongPassword!42",
      archiveType: EncryptedArchiveContainer.settingsBackupArchiveType,
      iterations: Self.testIterations
    )

    let (header, opened) = try EncryptedArchiveContainer.open(
      sealed,
      password: "StrongPassword!42",
      expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
    )
    #expect(opened == plaintext)
    #expect(header.formatVersion == EncryptedArchiveContainer.currentFormatVersion)
    #expect(header.archiveType == EncryptedArchiveContainer.settingsBackupArchiveType)

    #expect(throws: SettingsBackupError.authenticationFailed) {
      _ = try EncryptedArchiveContainer.open(
        sealed,
        password: "WrongPassword",
        expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
      )
    }

    #expect(throws: SettingsBackupError.unexpectedArchiveType("settings-backup")) {
      _ = try EncryptedArchiveContainer.open(
        sealed,
        password: "StrongPassword!42",
        expectedArchiveType: "task-archive"
      )
    }

    // Tamper with a ciphertext byte.
    var tampered = sealed
    tampered[tampered.count - 20] ^= 0xFF
    #expect(throws: SettingsBackupError.authenticationFailed) {
      _ = try EncryptedArchiveContainer.open(
        tampered,
        password: "StrongPassword!42",
        expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
      )
    }

    // Truncated archive.
    let truncated = Data(sealed.prefix(20))
    do {
      _ = try EncryptedArchiveContainer.open(
        truncated,
        password: "StrongPassword!42",
        expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
      )
      Issue.record("Expected corruptedArchive error for truncated file")
    } catch SettingsBackupError.corruptedArchive {
      // Expected.
    }
  }

  @Test("Payload round-trips all allowlisted fields and redacts passkeys")
  func payloadRoundTripAndRedaction() throws {
    let payload = makeSamplePayload()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let encoded = try encoder.encode(payload)
    let encodedString = String(decoding: encoded, as: UTF8.self)
    #expect(!encodedString.contains("SYNTHETIC_SECRET_PASSKEY"))

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(SettingsBackupPayload.self, from: encoded)
    #expect(decoded == payload)
    #expect(decoded.siteDefaults?.count == 1)
    #expect(decoded.watchFolder.discoveredDestinations?.count == 1)
  }

  @Test("Atomic generation promotion preserves prior backup when promotion fails")
  func atomicGenerationPreservesPriorArchive() throws {
    let tempDir = try makeTempDir("atomic")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let storage = SettingsBackupStorage(directoryURL: tempDir)
    let firstPayload = makeSamplePayload()
    let firstRecord = try storage.writeAndVerifyGeneration(
      payload: firstPayload,
      password: "Password#1",
      iterations: Self.testIterations,
      verifyRehearsal: true
    )
    let firstURL = try #require(storage.activeArchiveURL())
    let firstBytes = try Data(contentsOf: firstURL)

    var secondPayload = firstPayload
    secondPayload.ptSafeModeEnabled = false

    struct SimulatedFailure: Error {}
    do {
      _ = try storage.writeAndVerifyGeneration(
        payload: secondPayload,
        password: "Password#1",
        iterations: Self.testIterations,
        verifyRehearsal: true,
        beforePromoteHook: { throw SimulatedFailure() }
      )
      Issue.record("Expected simulated promotion failure")
    } catch {
      // Expected.
    }

    let indexAfterFailure = try #require(storage.loadMetadataIndex())
    #expect(indexAfterFailure.activeFilename == firstRecord.activeFilename)
    let bytesAfterFailure = try Data(contentsOf: firstURL)
    #expect(bytesAfterFailure == firstBytes)

    // Ensure no staging files remain.
    let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    #expect(!contents.contains { $0.hasPrefix(".staging-") })
  }

  @Test("Encrypted copy verifies SHA-256, rejects overwrite, unmounted volume, and flags warnings")
  func encryptedCopySafetyChecks() throws {
    let localDir = try makeTempDir("copy-local")
    let destDir = try makeTempDir("copy-dest")
    defer {
      try? FileManager.default.removeItem(at: localDir)
      try? FileManager.default.removeItem(at: destDir)
    }

    let storage = SettingsBackupStorage(directoryURL: localDir)
    let payload = makeSamplePayload()
    _ = try storage.writeAndVerifyGeneration(
      payload: payload,
      password: "Password#2",
      iterations: Self.testIterations,
      verifyRehearsal: false
    )

    let copyURL = destDir.appendingPathComponent("copy.pureptbackup")
    let result = try storage.saveEncryptedCopy(to: copyURL, overwrite: false)
    #expect(result.warnings.contains(.sameVolumeAsLocalBackup))
    #expect(result.byteSize > 0)

    let originalData = try Data(contentsOf: try #require(storage.activeArchiveURL()))
    let copiedData = try Data(contentsOf: copyURL)
    #expect(originalData == copiedData)

    // Overwrite disabled fails closed.
    #expect(throws: SettingsBackupError.destinationAlreadyExists("copy.pureptbackup")) {
      _ = try storage.saveEncryptedCopy(to: copyURL, overwrite: false)
    }

    let active = try #require(storage.activeArchiveURL())
    var damaged = originalData
    damaged[0] ^= 1
    try damaged.write(to: active)
    #expect(throws: SettingsBackupError.self) {
      try storage.saveEncryptedCopy(to: copyURL, overwrite: true)
    }
    #expect(try Data(contentsOf: copyURL) == copiedData)

    // Unmounted /Volumes path fails closed.
    let unmountedURL = URL(
      fileURLWithPath: "/Volumes/NonExistentPurePTNAS-\(UUID().uuidString)/b.pureptbackup")
    do {
      _ = try storage.inspectCopyDestination(unmountedURL)
      Issue.record("Expected destinationUnavailable for unmounted volume")
    } catch SettingsBackupError.destinationUnavailable {
      // Expected.
    }

    // Cloud sync warning heuristic.
    #expect(
      SettingsBackupStorage.detectCloudSyncProvider(
        forPath: "/Users/alice/Library/Mobile Documents/com~apple~CloudDocs/b.pureptbackup"
      ) == "iCloud Drive"
    )
    #expect(
      SettingsBackupStorage.detectCloudSyncProvider(forPath: "/Users/alice/Dropbox/b.pureptbackup")
        == "Dropbox"
    )
  }
}
