import Darwin
import Foundation

/// Outcome of a journaled transactional settings restore commit.
public struct RestoreCommitResult: Equatable, Sendable {
  /// Number of server profiles present after commit.
  public let profileCount: Int
  /// Number of RSS feeds present after commit.
  public let rssFeedCount: Int
  /// Persisted safety hold state activated upon commit.
  public let safetyHoldState: RestoreSafetyHoldState
  /// Incoming-to-effective server profile UUID map.
  public let profileIDRemap: [UUID: UUID]
  /// Incoming-to-effective RSS feed UUID map.
  public let rssFeedIDRemap: [UUID: UUID]

  /// Creates a restore commit result.
  public init(
    profileCount: Int,
    rssFeedCount: Int,
    safetyHoldState: RestoreSafetyHoldState,
    profileIDRemap: [UUID: UUID],
    rssFeedIDRemap: [UUID: UUID]
  ) {
    self.profileCount = profileCount
    self.rssFeedCount = rssFeedCount
    self.safetyHoldState = safetyHoldState
    self.profileIDRemap = profileIDRemap
    self.rssFeedIDRemap = rssFeedIDRemap
  }
}

/// Executes journaled, rollback-capable settings restore commits and crash recovery.
public struct SettingsRestoreCommitter: Sendable {
  /// Filename of the pending rollback snapshot.
  public static let rollbackFilename = "rollback-pending.json"
  /// Filename of the in-progress journal marker.
  public static let journalFilename = "journal-state.json"

  private struct DefaultsSnapshotEntry: Codable, Sendable {
    let key: String
    let boolValue: Bool?
    let doubleValue: Double?
    let stringValue: String?
    let dataValue: Data?
    let plistData: Data?

    init(key: String, userDefaults: UserDefaults) {
      self.key = key
      guard let raw = userDefaults.object(forKey: key) else {
        self.boolValue = nil
        self.doubleValue = nil
        self.stringValue = nil
        self.dataValue = nil
        self.plistData = nil
        return
      }
      if let data = raw as? Data {
        self.boolValue = nil
        self.doubleValue = nil
        self.stringValue = nil
        self.dataValue = data
        self.plistData = nil
      } else if let str = raw as? String {
        self.boolValue = nil
        self.doubleValue = nil
        self.stringValue = str
        self.dataValue = nil
        self.plistData = nil
      } else if let number = raw as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
          self.boolValue = number.boolValue
          self.doubleValue = nil
          self.plistData = nil
        } else {
          // Preserve exact integer/float/NaN/Infinity plist encoding (avoid JSON double coercion).
          self.boolValue = nil
          self.doubleValue = nil
          self.plistData = try? PropertyListSerialization.data(
            fromPropertyList: number,
            format: .binary,
            options: 0
          )
        }
        self.stringValue = nil
        self.dataValue = nil
      } else if let encoded = try? PropertyListSerialization.data(
        fromPropertyList: raw,
        format: .binary,
        options: 0
      ) {
        self.boolValue = nil
        self.doubleValue = nil
        self.stringValue = nil
        self.dataValue = nil
        self.plistData = encoded
      } else {
        self.boolValue = nil
        self.doubleValue = nil
        self.stringValue = nil
        self.dataValue = nil
        self.plistData = nil
      }
    }

    func apply(to userDefaults: UserDefaults) {
      if let dataValue {
        userDefaults.set(dataValue, forKey: key)
      } else if let stringValue {
        userDefaults.set(stringValue, forKey: key)
      } else if let boolValue {
        userDefaults.set(boolValue, forKey: key)
      } else if let doubleValue {
        userDefaults.set(doubleValue, forKey: key)
      } else if let plistData,
        let decoded = try? PropertyListSerialization.propertyList(
          from: plistData,
          options: [],
          format: nil
        )
      {
        userDefaults.set(decoded, forKey: key)
      } else {
        userDefaults.removeObject(forKey: key)
      }
    }
  }

  private struct RollbackSnapshot: Codable, Sendable {
    let defaultsEntries: [DefaultsSnapshotEntry]
    let rssRawData: Data?
  }

  private struct JournalState: Codable, Sendable {
    let inProgress: Bool
    let startedAt: Date
  }

  private static let managedDefaultsKeys: [String] = [
    AppPersistenceKeys.profiles,
    AppPersistenceKeys.selectedProfileID,
    AppPersistenceKeys.ptSafeModeEnabled,
    AppPersistenceKeys.hitAndRunPolicy,
    AppPersistenceKeys.trackerProfiles,
    AppPersistenceKeys.trackerProfilesUnreadableBackup,
    AppPersistenceKeys.trackerQuotaAlertPolicy,
    AppPersistenceKeys.reclaimCriteria,
    AppPersistenceKeys.confirmBeforeDelete,
    AppPersistenceKeys.watchFolderSettings,
    AppPersistenceKeys.notificationSettings,
    AppPersistenceKeys.pushNotificationSettings,
    AppPersistenceKeys.languageMode,
    AppPersistenceKeys.appearanceMode,
    AppPersistenceKeys.pollingInterval,
    AppPersistenceKeys.fleetPollingInterval,
    AppPersistenceKeys.pausePollingInBackground,
    AppPersistenceKeys.menuBarDisplayMode,
    AppPersistenceKeys.isSidebarSparklineExpanded,
    AppPersistenceKeys.isSidebarTrackersExpanded,
    AppPersistenceKeys.isSidebarLabelsExpanded,
    AppPersistenceKeys.torrentViewMode,
    AppPersistenceKeys.cardDensity,
    AppPersistenceKeys.dockBadgeMode,
    AppPersistenceKeys.autoCheckForUpdates,
    AppPersistenceKeys.updateCheckFrequency,
    AppPersistenceKeys.restoreSafetyHold,
    AppPersistenceKeys.restoredRSSFeedIDMap,
    AppPersistenceKeys.hasCompletedOnboarding,
  ]

  /// Creates a transactional restore committer.
  public init() {}

  /// Commits a resolved restore plan atomically with full rollback on error.
  ///
  /// Never deletes or overwrites existing Keychain secrets.
  public func commit(
    plan: SettingsRestorePlan,
    profileStore: PurePTStore,
    rssFeedStore: RSSFeedStore,
    userDefaults: UserDefaults,
    pushSecretStore: (any PushSecretStoring)? = nil,
    rollbackDirectoryURL: URL,
    beforeUserDefaultsWriteHook: (@Sendable () throws -> Void)? = nil,
    fileManager: FileManager = .default
  ) throws -> RestoreCommitResult {
    PurePTStore.persistenceLock.lock()
    defer { PurePTStore.persistenceLock.unlock() }
    let pending = rollbackDirectoryURL.appendingPathComponent(Self.journalFilename)
    guard !fileManager.fileExists(atPath: pending.path) else {
      throw SettingsBackupError.storageFailed("An interrupted restore still needs recovery.")
    }
    // Refuse to overwrite profiles that still hold unmigrated legacy plaintext passwords.
    let profileInspection = try profileStore.inspectPersistedProfilesReadOnly()
    if case .loaded(_, let hasLegacyPasswords) = profileInspection, hasLegacyPasswords {
      throw SettingsBackupError.incompleteOrCorruptSource(
        "Legacy plaintext server passwords have not migrated to Keychain yet."
      )
    }

    // Revalidate live state fingerprint immediately before writing.
    let (currentLive, _) = try SettingsBackupCaptureService.captureLiveSnapshot(
      profileStore: profileStore,
      rssFeedStore: rssFeedStore,
      userDefaults: userDefaults,
      pushSecretStore: pushSecretStore,
      appVersion: "restore-check",
      allowUnreadableTrackerProfiles: plan.replacesUnreadableTrackerProfiles
    )
    guard currentLive.stateFingerprint == plan.expectedLocalFingerprint,
      currentLive.hasUnreadableTrackerProfiles == plan.replacesUnreadableTrackerProfiles
    else {
      throw SettingsBackupError.stalePreview
    }

    var hold = plan.safetyHoldState
    hold.retainPendingReviews(from: RestoreSafetyHoldState.load(from: userDefaults))
    let survivingPushChannelIDs = Set(plan.finalPushNotifications.channels.map(\.id))
    hold.heldPushChannelIDs.formIntersection(survivingPushChannelIDs)
    hold.credentialsRequiringReentry.removeAll {
      $0.kind == .pushChannelSecret && !survivingPushChannelIDs.contains($0.targetID)
    }
    try ensurePrivateDirectory(rollbackDirectoryURL, fileManager: fileManager)
    let rollbackURL = rollbackDirectoryURL.appendingPathComponent(
      Self.rollbackFilename,
      isDirectory: false
    )
    let journalURL = rollbackDirectoryURL.appendingPathComponent(
      Self.journalFilename,
      isDirectory: false
    )

    // Capture rollback snapshot before touching any file or defaults key.
    let defaultsEntries = Self.managedDefaultsKeys.map {
      DefaultsSnapshotEntry(key: $0, userDefaults: userDefaults)
    }
    let priorRSSData = try rssFeedStore.rawPersistedDataForRollback()
    let rollbackSnapshot = RollbackSnapshot(
      defaultsEntries: defaultsEntries,
      rssRawData: priorRSSData
    )
    let rollbackData = try JSONEncoder().encode(rollbackSnapshot)
    try Self.writePrivateAtomic(rollbackData, to: rollbackURL)

    let journalData = try JSONEncoder().encode(JournalState(inProgress: true, startedAt: Date()))
    try Self.writePrivateAtomic(journalData, to: journalURL)

    do {
      let encodedRSS = try JSONEncoder().encode(plan.finalRSSFeeds)
      try rssFeedStore.restoreRawPersistedData(encodedRSS)

      if let beforeUserDefaultsWriteHook {
        try beforeUserDefaultsWriteHook()
      }

      try profileStore.saveProfiles(plan.finalProfiles)
      if let selectedID = plan.finalSelectedProfileID {
        profileStore.setSelectedProfileID(selectedID)
      }
      profileStore.setPTSafeModeEnabled(plan.finalPTSafeModeEnabled)
      try profileStore.saveHitAndRunPolicy(plan.finalHitAndRunPolicy)
      if let trackers = plan.finalTrackerProfiles {
        if plan.replacesUnreadableTrackerProfiles {
          try profileStore.replaceUnreadableTrackerProfiles(with: trackers)
        } else {
          try profileStore.saveTrackerProfiles(trackers)
        }
      }

      let encoder = JSONEncoder()
      userDefaults.set(
        try encoder.encode(plan.finalTrackerQuotaAlertPolicy),
        forKey: AppPersistenceKeys.trackerQuotaAlertPolicy
      )
      userDefaults.set(
        try encoder.encode(plan.finalReclaimCriteria),
        forKey: AppPersistenceKeys.reclaimCriteria
      )
      userDefaults.set(
        plan.finalConfirmBeforeDelete, forKey: AppPersistenceKeys.confirmBeforeDelete)
      userDefaults.set(
        try encoder.encode(plan.finalWatchFolder),
        forKey: AppPersistenceKeys.watchFolderSettings
      )
      userDefaults.set(
        try encoder.encode(plan.finalNotifications),
        forKey: AppPersistenceKeys.notificationSettings
      )
      userDefaults.set(
        try encoder.encode(plan.finalPushNotifications),
        forKey: AppPersistenceKeys.pushNotificationSettings
      )

      let prefs = plan.finalGeneralPreferences
      userDefaults.set(prefs.languageMode, forKey: AppPersistenceKeys.languageMode)
      userDefaults.set(prefs.appearanceMode, forKey: AppPersistenceKeys.appearanceMode)
      userDefaults.set(prefs.pollingInterval, forKey: AppPersistenceKeys.pollingInterval)
      userDefaults.set(prefs.fleetPollingInterval, forKey: AppPersistenceKeys.fleetPollingInterval)
      userDefaults.set(
        prefs.pausePollingInBackground,
        forKey: AppPersistenceKeys.pausePollingInBackground
      )
      userDefaults.set(prefs.menuBarDisplayMode, forKey: AppPersistenceKeys.menuBarDisplayMode)
      userDefaults.set(
        prefs.isSidebarSparklineExpanded,
        forKey: AppPersistenceKeys.isSidebarSparklineExpanded
      )
      userDefaults.set(
        prefs.isSidebarTrackersExpanded,
        forKey: AppPersistenceKeys.isSidebarTrackersExpanded
      )
      userDefaults.set(
        prefs.isSidebarLabelsExpanded,
        forKey: AppPersistenceKeys.isSidebarLabelsExpanded
      )
      userDefaults.set(prefs.torrentViewMode, forKey: AppPersistenceKeys.torrentViewMode)
      userDefaults.set(prefs.cardDensity, forKey: AppPersistenceKeys.cardDensity)
      userDefaults.set(prefs.dockBadgeMode, forKey: AppPersistenceKeys.dockBadgeMode)
      userDefaults.set(prefs.autoCheckForUpdates, forKey: AppPersistenceKeys.autoCheckForUpdates)
      userDefaults.set(prefs.updateCheckFrequency, forKey: AppPersistenceKeys.updateCheckFrequency)

      if plan.finalRestoredRSSFeedIDMap.isEmpty {
        userDefaults.removeObject(forKey: AppPersistenceKeys.restoredRSSFeedIDMap)
      } else {
        let encodedMap = Dictionary(
          uniqueKeysWithValues: plan.finalRestoredRSSFeedIDMap.map {
            ($0.key.uuidString, $0.value.uuidString)
          }
        )
        let mapEncoder = JSONEncoder()
        mapEncoder.outputFormatting = [.sortedKeys]
        userDefaults.set(
          try mapEncoder.encode(encodedMap),
          forKey: AppPersistenceKeys.restoredRSSFeedIDMap
        )
      }
      hold.save(to: userDefaults)
      guard userDefaults.synchronize() else {
        throw SettingsBackupError.storageFailed("Could not save restored settings.")
      }
      try fileManager.removeItem(at: journalURL)
      try? fileManager.removeItem(at: rollbackURL)

      return RestoreCommitResult(
        profileCount: plan.finalProfiles.count,
        rssFeedCount: plan.finalRSSFeeds.count,
        safetyHoldState: hold,
        profileIDRemap: plan.profileIDRemap,
        rssFeedIDRemap: plan.rssFeedIDRemap
      )
    } catch {
      do {
        try Self.applyRollback(
          rollbackSnapshot,
          rssFeedStore: rssFeedStore,
          userDefaults: userDefaults
        )
      } catch let rollbackError {
        throw SettingsBackupError.storageFailed(
          "Restore failed and rollback also failed: "
            + SensitiveTextRedactor.redactSensitiveText(rollbackError.localizedDescription)
        )
      }
      try fileManager.removeItem(at: journalURL)
      try? fileManager.removeItem(at: rollbackURL)
      throw error
    }
  }

  /// Automatically rolls back an interrupted restore if an in-progress journal exists on launch.
  @discardableResult
  public func recoverInterruptedRestoreIfNeeded(
    rssFeedStore: RSSFeedStore,
    userDefaults: UserDefaults,
    rollbackDirectoryURL: URL,
    fileManager: FileManager = .default
  ) throws -> Bool {
    let journalURL = rollbackDirectoryURL.appendingPathComponent(
      Self.journalFilename,
      isDirectory: false
    )
    let rollbackURL = rollbackDirectoryURL.appendingPathComponent(
      Self.rollbackFilename,
      isDirectory: false
    )
    guard fileManager.fileExists(atPath: journalURL.path) else {
      return false
    }
    let rollbackData: Data
    let snapshot: RollbackSnapshot
    do {
      rollbackData = try Data(contentsOf: rollbackURL)
      snapshot = try JSONDecoder().decode(RollbackSnapshot.self, from: rollbackData)
    } catch {
      throw SettingsBackupError.storageFailed(
        "Interrupted restore journal found, but rollback snapshot could not be read: "
          + SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }

    try Self.applyRollback(snapshot, rssFeedStore: rssFeedStore, userDefaults: userDefaults)
    try fileManager.removeItem(at: journalURL)
    try? fileManager.removeItem(at: rollbackURL)
    return true
  }

  private static func applyRollback(
    _ snapshot: RollbackSnapshot,
    rssFeedStore: RSSFeedStore,
    userDefaults: UserDefaults
  ) throws {
    for entry in snapshot.defaultsEntries {
      entry.apply(to: userDefaults)
    }
    try rssFeedStore.restoreRawPersistedData(snapshot.rssRawData)
    guard userDefaults.synchronize() else {
      throw SettingsBackupError.storageFailed("Could not persist the rollback.")
    }
  }

  private func ensurePrivateDirectory(_ url: URL, fileManager: FileManager) throws {
    try fileManager.createDirectory(
      at: url,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }

  private static func writePrivateAtomic(_ data: Data, to url: URL) throws {
    let tempURL = url.deletingLastPathComponent().appendingPathComponent(
      ".tmp-\(UUID().uuidString)",
      isDirectory: false
    )
    defer {
      if FileManager.default.fileExists(atPath: tempURL.path) {
        try? FileManager.default.removeItem(at: tempURL)
      }
    }
    let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { Darwin.close(fd) }
    try data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var remaining = rawBuffer.count
      var offset = 0
      while remaining > 0 {
        let written = Darwin.write(fd, base.advanced(by: offset), remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        offset += written
        remaining -= written
      }
    }
    guard Darwin.fsync(fd) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard Darwin.rename(tempURL.path, url.path) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }
}
