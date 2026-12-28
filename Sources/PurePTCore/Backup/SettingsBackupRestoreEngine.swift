import Foundation

/// Offline verification and isolated rehearsal report for an encrypted backup archive.
public struct BackupVerificationReport: Equatable, Sendable {
  /// Archive container format version.
  public let formatVersion: Int
  /// Settings payload schema version.
  public let schemaVersion: Int
  /// Timestamp when the backup was captured.
  public let capturedAt: Date
  /// App version recorded inside the backup.
  public let appVersion: String
  /// Validated record counts.
  public let recordCounts: BackupRecordCounts
  /// Excluded sensitive and transient categories.
  public let exclusions: [String]
  /// Whether the isolated rehearsal write and re-read succeeded.
  public let rehearsalSucceeded: Bool
  /// Timestamp when verification completed.
  public let verifiedAt: Date

  /// Creates an archive verification report.
  public init(
    formatVersion: Int,
    schemaVersion: Int,
    capturedAt: Date,
    appVersion: String,
    recordCounts: BackupRecordCounts,
    exclusions: [String],
    rehearsalSucceeded: Bool,
    verifiedAt: Date
  ) {
    self.formatVersion = formatVersion
    self.schemaVersion = schemaVersion
    self.capturedAt = capturedAt
    self.appVersion = appVersion
    self.recordCounts = recordCounts
    self.exclusions = exclusions
    self.rehearsalSucceeded = rehearsalSucceeded
    self.verifiedAt = verifiedAt
  }
}

/// Classification of an incoming backup entry compared against local settings.
public enum RestoreDiffStatus: String, Equatable, Sendable {
  /// Entry does not exist locally and can be added cleanly.
  case new
  /// Entry matches existing local state identically (idempotent no-op).
  case matched
  /// Entry conflicts with local state and requires an explicit resolution choice.
  case conflicting
  /// Entry is from an unsupported or unrecognized future slot.
  case unsupported
}

/// User-selected resolution for a conflicting restore item.
public enum RestoreConflictChoice: String, CaseIterable, Equatable, Sendable {
  /// Preserve the existing local setting unchanged.
  case keepLocal
  /// Replace the local setting with the backup value.
  case useBackup
  /// Keep both entries by remapping the incoming item to a fresh UUID.
  case keepBothRemapped
}

/// Field-level difference entry shown in the offline restore preview.
public struct RestoreDiffItem: Identifiable, Equatable, Sendable {
  /// Stable item identifier used to bind user conflict resolutions.
  public let id: String
  /// Category label (`"serverProfile"`, `"rssFeed"`, `"policy"`, `"preferences"`, etc.).
  public let category: String
  /// Human-readable item title.
  public let title: String
  /// Optional detail summary of local vs backup values (redacted).
  public let detail: String
  /// Comparison status against local settings.
  public let status: RestoreDiffStatus
  /// Allowed conflict choices for `.conflicting` items.
  public let availableChoices: [RestoreConflictChoice]
  /// Whether this item represents an ID collision targeting a different server endpoint.
  public let isIDCollision: Bool

  /// Creates a restore diff entry.
  public init(
    id: String,
    category: String,
    title: String,
    detail: String,
    status: RestoreDiffStatus,
    availableChoices: [RestoreConflictChoice] = [],
    isIDCollision: Bool = false
  ) {
    self.id = id
    self.category = category
    self.title = SensitiveTextRedactor.redactSensitiveText(title)
    self.detail = SensitiveTextRedactor.redactSensitiveText(detail)
    self.status = status
    self.availableChoices = availableChoices
    self.isIDCollision = isIDCollision
  }
}

/// Warning raised when applying a backup would relax a safety or protection control.
public struct SafetyWeakeningWarning: Identifiable, Equatable, Sendable {
  /// Stable identifier that must be acknowledged before commit.
  public let id: String
  /// Short localized title.
  public let title: String
  /// Detailed explanation comparing current vs backup behavior.
  public let detail: String

  /// Creates a safety weakening warning.
  public init(id: String, title: String, detail: String) {
    self.id = id
    self.title = title
    self.detail = detail
  }
}

/// Warning raised when a restored path points to a different home folder, missing dir, or mount.
public struct RestoredFolderWarning: Identifiable, Equatable, Sendable {
  /// Kind of folder or mount discrepancy.
  public enum Kind: String, Equatable, Sendable {
    /// Path references a different macOS user home directory.
    case differentHomeFolder
    /// Local directory does not currently exist on this Mac.
    case missingLocalFolder
    /// Path targets a `/Volumes/<name>` mount that is not currently mounted.
    case unmountedVolume
  }

  /// Stable identifier.
  public let id: String
  /// Discrepancy kind.
  public let kind: Kind
  /// Human-readable source label (e.g. watch folder or profile name).
  public let sourceLabel: String
  /// Referenced path string.
  public let path: String

  /// Creates a restored folder warning.
  public init(id: String, kind: Kind, sourceLabel: String, path: String) {
    self.id = id
    self.kind = kind
    self.sourceLabel = SensitiveTextRedactor.redactSensitiveText(sourceLabel)
    self.path = SensitiveTextRedactor.redactSensitiveText(path)
  }
}

/// Complete offline restore preview generated without mutating live stores or Keychain.
public struct SettingsRestorePreview: Equatable, Sendable {
  /// Decoded backup payload.
  public let payload: SettingsBackupPayload
  /// Local live settings snapshot captured when the preview was built.
  public let liveSnapshot: LiveSettingsSnapshot
  /// Field-level diff entries.
  public let diffItems: [RestoreDiffItem]
  /// Safety weakening warnings requiring explicit confirmation.
  public let safetyWeakenings: [SafetyWeakeningWarning]
  /// Stale folder, home-directory, and unmounted NAS volume warnings.
  public let folderWarnings: [RestoredFolderWarning]
  /// Excluded credentials requiring re-entry after restore.
  public let credentialsRequiringReentry: [CredentialReentryItem]
  /// Timestamp when the preview was generated.
  public let generatedAt: Date

  /// Creates a restore preview.
  public init(
    payload: SettingsBackupPayload,
    liveSnapshot: LiveSettingsSnapshot,
    diffItems: [RestoreDiffItem],
    safetyWeakenings: [SafetyWeakeningWarning],
    folderWarnings: [RestoredFolderWarning],
    credentialsRequiringReentry: [CredentialReentryItem],
    generatedAt: Date = Date()
  ) {
    self.payload = payload
    self.liveSnapshot = liveSnapshot
    self.diffItems = diffItems
    self.safetyWeakenings = safetyWeakenings
    self.folderWarnings = folderWarnings
    self.credentialsRequiringReentry = credentialsRequiringReentry
    self.generatedAt = generatedAt
  }
}

/// Resolved, validated restore plan ready for journaled transactional commit.
public struct SettingsRestorePlan: Equatable, Sendable {
  /// Fingerprint of the live settings snapshot expected at commit time.
  public let expectedLocalFingerprint: String
  /// Final server profiles to persist (passwords empty).
  public let finalProfiles: [ServerProfile]
  /// Final selected server profile UUID.
  public let finalSelectedProfileID: UUID?
  /// Final PT Safe Mode flag.
  public let finalPTSafeModeEnabled: Bool
  /// Final Hit & Run policy.
  public let finalHitAndRunPolicy: HitAndRunPolicy
  /// Final tracker quota alert policy.
  public let finalTrackerQuotaAlertPolicy: TrackerQuotaAlertPolicy
  /// Final disk reclaim criteria.
  public let finalReclaimCriteria: ReclaimCriteria
  /// Final confirm-before-delete toggle.
  public let finalConfirmBeforeDelete: Bool
  /// Final RSS feeds (restored feeds always start with `hasCompletedInitialBaseline = false`).
  public let finalRSSFeeds: [RSSFeed]
  /// Final watch folder settings with remapped profile references.
  public let finalWatchFolder: BackupWatchFolderSettings
  /// Final local macOS notification settings.
  public let finalNotifications: NotificationSettings
  /// Final external push notification settings.
  public let finalPushNotifications: PushNotificationSettings
  /// Final general preferences.
  public let finalGeneralPreferences: BackupGeneralPreferences
  /// Safety hold state persisted immediately upon commit.
  public let safetyHoldState: RestoreSafetyHoldState
  /// Incoming-to-effective profile UUID map after conflict remapping.
  public let profileIDRemap: [UUID: UUID]
  /// Incoming-to-effective RSS feed UUID map after conflict remapping.
  public let rssFeedIDRemap: [UUID: UUID]

  /// Creates a resolved restore plan.
  public init(
    expectedLocalFingerprint: String,
    finalProfiles: [ServerProfile],
    finalSelectedProfileID: UUID?,
    finalPTSafeModeEnabled: Bool,
    finalHitAndRunPolicy: HitAndRunPolicy,
    finalTrackerQuotaAlertPolicy: TrackerQuotaAlertPolicy,
    finalReclaimCriteria: ReclaimCriteria,
    finalConfirmBeforeDelete: Bool,
    finalRSSFeeds: [RSSFeed],
    finalWatchFolder: BackupWatchFolderSettings,
    finalNotifications: NotificationSettings,
    finalPushNotifications: PushNotificationSettings,
    finalGeneralPreferences: BackupGeneralPreferences,
    safetyHoldState: RestoreSafetyHoldState,
    profileIDRemap: [UUID: UUID],
    rssFeedIDRemap: [UUID: UUID]
  ) {
    self.expectedLocalFingerprint = expectedLocalFingerprint
    self.finalProfiles = finalProfiles
    self.finalSelectedProfileID = finalSelectedProfileID
    self.finalPTSafeModeEnabled = finalPTSafeModeEnabled
    self.finalHitAndRunPolicy = finalHitAndRunPolicy
    self.finalTrackerQuotaAlertPolicy = finalTrackerQuotaAlertPolicy
    self.finalReclaimCriteria = finalReclaimCriteria
    self.finalConfirmBeforeDelete = finalConfirmBeforeDelete
    self.finalRSSFeeds = finalRSSFeeds
    self.finalWatchFolder = finalWatchFolder
    self.finalNotifications = finalNotifications
    self.finalPushNotifications = finalPushNotifications
    self.finalGeneralPreferences = finalGeneralPreferences
    self.safetyHoldState = safetyHoldState
    self.profileIDRemap = profileIDRemap
    self.rssFeedIDRemap = rssFeedIDRemap
  }
}

/// Offline verifier, isolated rehearsal runner, field-level differ, and conflict resolver.
public enum SettingsBackupRestoreEngine: Sendable {
  /// Opens, validates, and rehearses restoring an archive inside an isolated ephemeral store.
  public static func testArchive(
    at url: URL,
    password: String,
    now: Date = Date()
  ) throws -> BackupVerificationReport {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }
    let (header, plaintext) = try EncryptedArchiveContainer.open(
      data,
      password: password,
      expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
    )

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let payload: SettingsBackupPayload
    do {
      payload = try decoder.decode(SettingsBackupPayload.self, from: plaintext)
    } catch {
      throw SettingsBackupError.corruptedArchive("Could not decode backup payload JSON.")
    }
    try validatePayload(payload)

    // Rehearse write + read into an isolated ephemeral store without touching live state.
    let rehearsalSucceeded = try runIsolatedRehearsal(payload: payload)

    return BackupVerificationReport(
      formatVersion: header.formatVersion,
      schemaVersion: payload.schemaVersion,
      capturedAt: payload.capturedAt,
      appVersion: payload.appVersion,
      recordCounts: payload.recordCounts,
      exclusions: payload.exclusions.excludedCategories,
      rehearsalSucceeded: rehearsalSucceeded,
      verifiedAt: now
    )
  }

  /// Validates schema version, record consistency, and internal profile/feed references.
  public static func validatePayload(_ payload: SettingsBackupPayload) throws {
    guard payload.schemaVersion <= SettingsBackupPayload.currentSchemaVersion else {
      throw SettingsBackupError.unsupportedSchemaVersion(payload.schemaVersion)
    }
    guard payload.schemaVersion >= 1 else {
      throw SettingsBackupError.corruptedArchive("Invalid payload schema version.")
    }

    let profileIDs = payload.serverProfiles.map(\.id)
    if Set(profileIDs).count != profileIDs.count {
      throw SettingsBackupError.validationFailed("Duplicate server profile IDs in backup.")
    }
    let feedIDs = payload.rssFeeds.map(\.id)
    if Set(feedIDs).count != feedIDs.count {
      throw SettingsBackupError.validationFailed("Duplicate RSS feed IDs in backup.")
    }
    if let selectedID = payload.selectedProfileID,
      !payload.serverProfiles.isEmpty,
      !profileIDs.contains(selectedID)
    {
      throw SettingsBackupError.validationFailed("Selected profile ID does not exist in backup.")
    }
  }

  /// Builds a complete offline restore preview without mutating live stores or Keychain.
  public static func buildRestorePreview(
    archiveURL: URL,
    password: String,
    liveSnapshot: LiveSettingsSnapshot,
    homeDirectoryPath: String = NSHomeDirectory(),
    fileManager: FileManager = .default,
    now: Date = Date()
  ) throws -> SettingsRestorePreview {
    let data: Data
    do {
      data = try Data(contentsOf: archiveURL)
    } catch {
      throw SettingsBackupError.storageFailed(error.localizedDescription)
    }
    let (_, plaintext) = try EncryptedArchiveContainer.open(
      data,
      password: password,
      expectedArchiveType: EncryptedArchiveContainer.settingsBackupArchiveType
    )

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let payload: SettingsBackupPayload
    do {
      payload = try decoder.decode(SettingsBackupPayload.self, from: plaintext)
    } catch {
      throw SettingsBackupError.corruptedArchive("Could not decode backup payload JSON.")
    }
    try validatePayload(payload)

    let diffItems = buildDiffItems(payload: payload, liveSnapshot: liveSnapshot)
    let safetyWeakenings = detectSafetyWeakenings(payload: payload, liveSnapshot: liveSnapshot)
    let folderWarnings = detectFolderWarnings(
      payload: payload,
      homeDirectoryPath: homeDirectoryPath,
      fileManager: fileManager
    )

    return SettingsRestorePreview(
      payload: payload,
      liveSnapshot: liveSnapshot,
      diffItems: diffItems,
      safetyWeakenings: safetyWeakenings,
      folderWarnings: folderWarnings,
      credentialsRequiringReentry: payload.credentialsRequiringReentry,
      generatedAt: now
    )
  }

  /// Resolves user conflict choices and safety acknowledgements into a commit-ready plan.
  public static func resolveRestorePlan(
    preview: SettingsRestorePreview,
    conflictChoices: [String: RestoreConflictChoice],
    acknowledgedWeakeningIDs: Set<String>,
    now: Date = Date()
  ) throws -> SettingsRestorePlan {
    let unresolvedConflicts = preview.diffItems.filter {
      $0.status == .conflicting && conflictChoices[$0.id] == nil
    }.map(\.id)
    guard unresolvedConflicts.isEmpty else {
      throw SettingsBackupError.unresolvedConflicts(unresolvedConflicts)
    }

    let unacknowledged = preview.safetyWeakenings.filter {
      !acknowledgedWeakeningIDs.contains($0.id)
    }.map(\.id)
    guard unacknowledged.isEmpty else {
      throw SettingsBackupError.unacknowledgedSafetyWeakenings(unacknowledged)
    }

    let live = preview.liveSnapshot
    let payload = preview.payload

    // 1. Resolve server profiles and build UUID remap map.
    var finalProfiles = live.serverProfiles
    var profileIDRemap: [UUID: UUID] = [:]
    var heldProfileIDs = Set<UUID>()
    var credentialItems: [CredentialReentryItem] = []

    for backupProfile in payload.serverProfiles {
      let diffID = "profile:\(backupProfile.id.uuidString)"
      if let localIndex = finalProfiles.firstIndex(where: { $0.id == backupProfile.id }) {
        let localProfile = finalProfiles[localIndex]
        if profilesEffectivelyMatch(backupProfile, localProfile) {
          profileIDRemap[backupProfile.id] = localProfile.id
        } else {
          let choice = conflictChoices[diffID] ?? .keepLocal
          let isCollision =
            localProfile.normalizedEndpointKey != backupProfile.normalizedEndpointKey
          if isCollision && choice == .useBackup {
            throw SettingsBackupError.validationFailed(
              "Cannot overwrite a colliding server profile endpoint in place."
            )
          }
          switch choice {
          case .keepLocal:
            profileIDRemap[backupProfile.id] = localProfile.id
          case .useBackup:
            let updated = backupProfile.toServerProfile(withID: localProfile.id)
            finalProfiles[localIndex] = updated
            profileIDRemap[backupProfile.id] = localProfile.id
            heldProfileIDs.insert(localProfile.id)
            if backupProfile.hadStoredCredential {
              credentialItems.append(
                CredentialReentryItem(
                  kind: .serverPassword,
                  targetID: localProfile.id,
                  displayName: updated.name
                )
              )
            }
          case .keepBothRemapped:
            let remappedID = UUID()
            let added = backupProfile.toServerProfile(withID: remappedID)
            finalProfiles.append(added)
            profileIDRemap[backupProfile.id] = remappedID
            heldProfileIDs.insert(remappedID)
            if backupProfile.hadStoredCredential {
              credentialItems.append(
                CredentialReentryItem(
                  kind: .serverPassword,
                  targetID: remappedID,
                  displayName: added.name
                )
              )
            }
          }
        }
      } else {
        let added = backupProfile.toServerProfile()
        finalProfiles.append(added)
        profileIDRemap[backupProfile.id] = added.id
        heldProfileIDs.insert(added.id)
        if backupProfile.hadStoredCredential {
          credentialItems.append(
            CredentialReentryItem(
              kind: .serverPassword,
              targetID: added.id,
              displayName: added.name
            )
          )
        }
      }
    }

    let finalSelectedProfileID: UUID?
    if let incomingSelected = payload.selectedProfileID,
      let mappedSelected = profileIDRemap[incomingSelected]
    {
      if let localSelected = live.selectedProfileID,
        live.serverProfiles.contains(where: { $0.id == localSelected }),
        heldProfileIDs.contains(mappedSelected),
        live.serverProfiles.contains(where: { $0.id == incomingSelected }),
        conflictChoices["profile:\(incomingSelected.uuidString)"] == .keepBothRemapped
      {
        finalSelectedProfileID = mappedSelected
      } else if live.selectedProfileID == nil {
        finalSelectedProfileID = mappedSelected
      } else {
        finalSelectedProfileID = live.selectedProfileID
      }
    } else {
      finalSelectedProfileID = live.selectedProfileID ?? finalProfiles.first?.id
    }

    // 2. Resolve RSS feeds (never duplicate identical feeds; always hold & reset baseline).
    var finalRSSFeeds = live.rssFeeds
    var rssFeedIDRemap: [UUID: UUID] = [:]
    var heldRSSFeedIDs = Set<UUID>()

    for backupFeed in payload.rssFeeds {
      let diffID = "rss:\(backupFeed.id.uuidString)"
      if let localIndex = finalRSSFeeds.firstIndex(where: { $0.id == backupFeed.id }) {
        let localFeed = finalRSSFeeds[localIndex]
        if rssFeedsEffectivelyMatch(backupFeed, localFeed) {
          rssFeedIDRemap[backupFeed.id] = localFeed.id
        } else {
          let choice = conflictChoices[diffID] ?? .keepLocal
          let urlChanged =
            SensitiveTextRedactor.redactTrackerURL(backupFeed.redactedURLPreview)
            != SensitiveTextRedactor.redactTrackerURL(localFeed.redactedURLPreview)
          if urlChanged && choice == .useBackup {
            throw SettingsBackupError.validationFailed(
              "Cannot overwrite an RSS feed with a different URL in place."
            )
          }
          switch choice {
          case .keepLocal:
            rssFeedIDRemap[backupFeed.id] = localFeed.id
          case .useBackup:
            let updated = backupFeed.toRSSFeed(
              withID: localFeed.id,
              preservingSeenKeys: localFeed.seenItemKeys
            )
            finalRSSFeeds[localIndex] = updated
            rssFeedIDRemap[backupFeed.id] = localFeed.id
            heldRSSFeedIDs.insert(localFeed.id)
            credentialItems.append(
              CredentialReentryItem(
                kind: .rssFeedURL,
                targetID: localFeed.id,
                displayName: updated.name
              )
            )
          case .keepBothRemapped:
            let remappedID = UUID()
            let added = backupFeed.toRSSFeed(withID: remappedID)
            finalRSSFeeds.append(added)
            rssFeedIDRemap[backupFeed.id] = remappedID
            heldRSSFeedIDs.insert(remappedID)
            credentialItems.append(
              CredentialReentryItem(
                kind: .rssFeedURL,
                targetID: remappedID,
                displayName: added.name
              )
            )
          }
        }
      } else if let matchedByContent = finalRSSFeeds.first(where: {
        rssFeedsEffectivelyMatch(backupFeed, $0)
      }) {
        rssFeedIDRemap[backupFeed.id] = matchedByContent.id
      } else {
        let added = backupFeed.toRSSFeed()
        finalRSSFeeds.append(added)
        rssFeedIDRemap[backupFeed.id] = added.id
        heldRSSFeedIDs.insert(added.id)
        credentialItems.append(
          CredentialReentryItem(
            kind: .rssFeedURL,
            targetID: added.id,
            displayName: added.name
          )
        )
      }
    }

    // 3. Scalar & policy fields.
    func shouldUseBackup(id: String) -> Bool {
      guard let item = preview.diffItems.first(where: { $0.id == id }) else {
        return false
      }
      if item.status == .new { return true }
      if item.status == .matched { return false }
      return conflictChoices[id] == .useBackup
    }

    let finalPTSafeMode =
      shouldUseBackup(id: "policy:ptSafeMode")
      ? payload.ptSafeModeEnabled
      : live.ptSafeModeEnabled
    let finalConfirmBeforeDelete =
      shouldUseBackup(id: "policy:confirmBeforeDelete")
      ? payload.confirmBeforeDelete
      : live.confirmBeforeDelete
    let finalHitAndRunPolicy =
      shouldUseBackup(id: "policy:hitAndRun")
      ? payload.hitAndRunPolicy
      : live.hitAndRunPolicy
    let finalQuotaPolicy =
      shouldUseBackup(id: "policy:trackerQuota")
      ? payload.trackerQuotaAlertPolicy
      : live.trackerQuotaAlertPolicy
    let finalReclaimCriteria =
      shouldUseBackup(id: "policy:reclaimCriteria")
      ? payload.reclaimCriteria
      : live.reclaimCriteria

    let useBackupWatchFolder = shouldUseBackup(id: "watchFolder")
    let finalWatchFolder: BackupWatchFolderSettings
    if useBackupWatchFolder {
      var remappedDestinations: [UUID: BackupDiscoveredDestination]?
      if let incomingDestinations = payload.watchFolder.discoveredDestinations {
        var mapped: [UUID: BackupDiscoveredDestination] = [:]
        for (oldID, dest) in incomingDestinations {
          let newID = profileIDRemap[oldID] ?? oldID
          mapped[newID] = dest
        }
        remappedDestinations = mapped
      }
      finalWatchFolder = BackupWatchFolderSettings(
        isEnabled: payload.watchFolder.isEnabled,
        folderPath: payload.watchFolder.folderPath,
        importMode: payload.watchFolder.importMode,
        autoAddDownloadDir: payload.watchFolder.autoAddDownloadDir,
        autoAddPaused: payload.watchFolder.autoAddPaused,
        moveToTrashAfterImport: payload.watchFolder.moveToTrashAfterImport,
        discoveredDestinations: remappedDestinations
      )
    } else {
      finalWatchFolder = live.watchFolder
    }

    let finalNotifications =
      shouldUseBackup(id: "notifications")
      ? payload.notifications
      : live.notifications

    let useBackupPush = shouldUseBackup(id: "pushNotifications")
    let finalPushNotifications =
      useBackupPush
      ? payload.pushNotifications.toPushNotificationSettings()
      : live.pushNotifications
    if useBackupPush {
      let secretChannelSet = Set(payload.pushNotifications.channelIDsRequiringSecrets)
      for channel in payload.pushNotifications.channels where secretChannelSet.contains(channel.id)
      {
        credentialItems.append(
          CredentialReentryItem(
            kind: .pushChannelSecret,
            targetID: channel.id,
            displayName: channel.name
          )
        )
      }
    }

    let finalGeneralPreferences =
      shouldUseBackup(id: "generalPreferences")
      ? payload.generalPreferences
      : live.generalPreferences

    // Ensure every restored profile/feed/automation starts in safety hold.
    let holdWatchFolder = useBackupWatchFolder && finalWatchFolder.isEnabled
    let holdNotifications =
      (shouldUseBackup(id: "notifications") && finalNotifications.isEnabled)
      || (useBackupPush && finalPushNotifications.hasActiveDeliveryTarget)

    let safetyHoldState = RestoreSafetyHoldState(
      heldProfileIDs: heldProfileIDs,
      heldRSSFeedIDs: heldRSSFeedIDs,
      holdWatchFolder: holdWatchFolder,
      holdOutgoingNotifications: holdNotifications,
      restoredAt: now,
      credentialsRequiringReentry: credentialItems
    )

    return SettingsRestorePlan(
      expectedLocalFingerprint: live.stateFingerprint,
      finalProfiles: finalProfiles,
      finalSelectedProfileID: finalSelectedProfileID,
      finalPTSafeModeEnabled: finalPTSafeMode,
      finalHitAndRunPolicy: finalHitAndRunPolicy,
      finalTrackerQuotaAlertPolicy: finalQuotaPolicy,
      finalReclaimCriteria: finalReclaimCriteria,
      finalConfirmBeforeDelete: finalConfirmBeforeDelete,
      finalRSSFeeds: finalRSSFeeds,
      finalWatchFolder: finalWatchFolder,
      finalNotifications: finalNotifications,
      finalPushNotifications: finalPushNotifications,
      finalGeneralPreferences: finalGeneralPreferences,
      safetyHoldState: safetyHoldState,
      profileIDRemap: profileIDRemap,
      rssFeedIDRemap: rssFeedIDRemap
    )
  }

  private final class RehearsalUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? {
      lock.withLock { storage[defaultName] }
    }

    override func data(forKey defaultName: String) -> Data? {
      lock.withLock { storage[defaultName] as? Data }
    }

    override func string(forKey defaultName: String) -> String? {
      lock.withLock { storage[defaultName] as? String }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
      lock.withLock {
        if let value {
          storage[defaultName] = value
        } else {
          storage.removeValue(forKey: defaultName)
        }
      }
    }

    override func removeObject(forKey defaultName: String) {
      lock.withLock { _ = storage.removeValue(forKey: defaultName) }
    }

    override func synchronize() -> Bool { true }
  }

  private static func runIsolatedRehearsal(payload: SettingsBackupPayload) throws -> Bool {
    let defaults = RehearsalUserDefaults()

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("purept-rehearsal-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let credentialStore = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: credentialStore)
    let rssFileURL = tempDir.appendingPathComponent("rss-feeds-v1.json", isDirectory: false)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credentialStore,
      fileURL: rssFileURL
    )

    let profiles = payload.serverProfiles.map { $0.toServerProfile() }
    try profileStore.saveProfiles(profiles)
    if let selectedID = payload.selectedProfileID {
      profileStore.setSelectedProfileID(selectedID)
    }
    profileStore.setPTSafeModeEnabled(payload.ptSafeModeEnabled)
    try profileStore.saveHitAndRunPolicy(payload.hitAndRunPolicy)

    let feeds = payload.rssFeeds.map { $0.toRSSFeed() }
    try rssStore.saveFeeds(feeds)
    try rssStore.flush()

    let reloadedProfiles = try profileStore.inspectPersistedProfilesReadOnly()
    let loadedProfileCount: Int
    switch reloadedProfiles {
    case .empty:
      loadedProfileCount = 0
    case .loaded(let list, _):
      loadedProfileCount = list.count
    }
    let reloadedFeeds = rssStore.loadFeeds()

    guard loadedProfileCount == profiles.count && reloadedFeeds.count == feeds.count else {
      throw SettingsBackupError.validationFailed("Rehearsal record count mismatch.")
    }
    return true
  }

  private static func buildDiffItems(
    payload: SettingsBackupPayload,
    liveSnapshot: LiveSettingsSnapshot
  ) -> [RestoreDiffItem] {
    var items: [RestoreDiffItem] = []

    for backupProfile in payload.serverProfiles {
      let id = "profile:\(backupProfile.id.uuidString)"
      if let local = liveSnapshot.serverProfiles.first(where: { $0.id == backupProfile.id }) {
        if profilesEffectivelyMatch(backupProfile, local) {
          items.append(
            RestoreDiffItem(
              id: id,
              category: "serverProfile",
              title: backupProfile.name,
              detail: backupProfile.normalizedEndpointKey,
              status: .matched
            )
          )
        } else {
          let isCollision = local.normalizedEndpointKey != backupProfile.normalizedEndpointKey
          let detail =
            isCollision
            ? L10n.format(
              "ID collision: local %@ vs backup %@",
              local.normalizedEndpointKey,
              backupProfile.normalizedEndpointKey
            )
            : L10n.format(
              "Settings differ for %@",
              backupProfile.normalizedEndpointKey
            )
          let choices: [RestoreConflictChoice] =
            isCollision
            ? [.keepBothRemapped, .keepLocal]
            : [.keepLocal, .useBackup, .keepBothRemapped]
          items.append(
            RestoreDiffItem(
              id: id,
              category: "serverProfile",
              title: backupProfile.name,
              detail: detail,
              status: .conflicting,
              availableChoices: choices,
              isIDCollision: isCollision
            )
          )
        }
      } else {
        items.append(
          RestoreDiffItem(
            id: id,
            category: "serverProfile",
            title: backupProfile.name,
            detail: backupProfile.normalizedEndpointKey,
            status: .new
          )
        )
      }
    }

    for backupFeed in payload.rssFeeds {
      let id = "rss:\(backupFeed.id.uuidString)"
      if let local = liveSnapshot.rssFeeds.first(where: { $0.id == backupFeed.id }) {
        if rssFeedsEffectivelyMatch(backupFeed, local) {
          items.append(
            RestoreDiffItem(
              id: id,
              category: "rssFeed",
              title: backupFeed.name,
              detail: backupFeed.redactedURLPreview,
              status: .matched
            )
          )
        } else {
          let urlChanged =
            SensitiveTextRedactor.redactTrackerURL(backupFeed.redactedURLPreview)
            != SensitiveTextRedactor.redactTrackerURL(local.redactedURLPreview)
          let choices: [RestoreConflictChoice] =
            urlChanged
            ? [.keepLocal, .keepBothRemapped]
            : [.keepLocal, .useBackup, .keepBothRemapped]
          items.append(
            RestoreDiffItem(
              id: id,
              category: "rssFeed",
              title: backupFeed.name,
              detail: backupFeed.redactedURLPreview,
              status: .conflicting,
              availableChoices: choices
            )
          )
        }
      } else if liveSnapshot.rssFeeds.contains(where: { rssFeedsEffectivelyMatch(backupFeed, $0) })
      {
        items.append(
          RestoreDiffItem(
            id: id,
            category: "rssFeed",
            title: backupFeed.name,
            detail: backupFeed.redactedURLPreview,
            status: .matched
          )
        )
      } else {
        items.append(
          RestoreDiffItem(
            id: id,
            category: "rssFeed",
            title: backupFeed.name,
            detail: backupFeed.redactedURLPreview,
            status: .new
          )
        )
      }
    }

    appendScalarDiff(
      items: &items,
      id: "policy:ptSafeMode",
      category: "policy",
      title: L10n.string("PT Safe Mode"),
      matches: payload.ptSafeModeEnabled == liveSnapshot.ptSafeModeEnabled,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "policy:confirmBeforeDelete",
      category: "policy",
      title: L10n.string("Confirm Before Delete"),
      matches: payload.confirmBeforeDelete == liveSnapshot.confirmBeforeDelete,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "policy:hitAndRun",
      category: "policy",
      title: L10n.string("Hit & Run Policy"),
      matches: payload.hitAndRunPolicy == liveSnapshot.hitAndRunPolicy,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "policy:trackerQuota",
      category: "policy",
      title: L10n.string("Tracker Quota Alerts"),
      matches: payload.trackerQuotaAlertPolicy == liveSnapshot.trackerQuotaAlertPolicy,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "policy:reclaimCriteria",
      category: "policy",
      title: L10n.string("Disk Reclaimer Criteria"),
      matches: payload.reclaimCriteria == liveSnapshot.reclaimCriteria,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "watchFolder",
      category: "automation",
      title: L10n.string("Watch Folder"),
      matches: payload.watchFolder == liveSnapshot.watchFolder,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "notifications",
      category: "notifications",
      title: L10n.string("macOS Notifications"),
      matches: payload.notifications == liveSnapshot.notifications,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "pushNotifications",
      category: "notifications",
      title: L10n.string("Push Notification Channels"),
      matches: payload.pushNotifications.toPushNotificationSettings()
        == liveSnapshot.pushNotifications,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )
    appendScalarDiff(
      items: &items,
      id: "generalPreferences",
      category: "preferences",
      title: L10n.string("General Preferences"),
      matches: payload.generalPreferences == liveSnapshot.generalPreferences,
      isClean: liveSnapshot.serverProfiles.isEmpty
    )

    if let siteDefaults = payload.siteDefaults, !siteDefaults.isEmpty {
      for entry in siteDefaults {
        items.append(
          RestoreDiffItem(
            id: "siteDefault:\(entry.id)",
            category: "siteDefaults",
            title: entry.key,
            detail: L10n.string("Unsupported in this version of PurePT."),
            status: .unsupported
          )
        )
      }
    }

    return items
  }

  private static func appendScalarDiff(
    items: inout [RestoreDiffItem],
    id: String,
    category: String,
    title: String,
    matches: Bool,
    isClean: Bool
  ) {
    if matches {
      items.append(
        RestoreDiffItem(id: id, category: category, title: title, detail: "", status: .matched))
    } else if isClean {
      items.append(
        RestoreDiffItem(id: id, category: category, title: title, detail: "", status: .new))
    } else {
      items.append(
        RestoreDiffItem(
          id: id,
          category: category,
          title: title,
          detail: "",
          status: .conflicting,
          availableChoices: [.keepLocal, .useBackup]
        )
      )
    }
  }

  private static func detectSafetyWeakenings(
    payload: SettingsBackupPayload,
    liveSnapshot: LiveSettingsSnapshot
  ) -> [SafetyWeakeningWarning] {
    var warnings: [SafetyWeakeningWarning] = []

    if liveSnapshot.ptSafeModeEnabled && !payload.ptSafeModeEnabled {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:ptSafeMode",
          title: L10n.string("PT Safe Mode would be turned off"),
          detail: L10n.string("Backup disables PT Safe Mode (DHT/PeX/LPD protection).")
        )
      )
    }

    if liveSnapshot.confirmBeforeDelete && !payload.confirmBeforeDelete {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:confirmBeforeDelete",
          title: L10n.string("Delete confirmation would be turned off"),
          detail: L10n.string("Backup removes the confirmation prompt before deleting torrents.")
        )
      )
    }

    if isHitAndRunPolicyWeaker(
      incoming: payload.hitAndRunPolicy, than: liveSnapshot.hitAndRunPolicy)
    {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:hitAndRun",
          title: L10n.string("Hit & Run protection would be weakened"),
          detail: L10n.string(
            "Backup disables H&R checks, lowers seed/ratio targets, or removes tracker overrides."
          )
        )
      )
    }

    if liveSnapshot.watchFolder.autoAddPaused && !payload.watchFolder.autoAddPaused {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:watchAutoAddPaused",
          title: L10n.string("Watch folder torrents would start immediately"),
          detail: L10n.string("Backup disables paused auto-add for watched .torrent files.")
        )
      )
    }

    if !liveSnapshot.watchFolder.moveToTrashAfterImport
      && payload.watchFolder.moveToTrashAfterImport
    {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:watchMoveToTrash",
          title: L10n.string("Watch folder would move imported files to Trash"),
          detail: L10n.string("Backup enables moving imported .torrent files to Trash.")
        )
      )
    }

    return warnings
  }

  private static func isHitAndRunPolicyWeaker(
    incoming: HitAndRunPolicy,
    than current: HitAndRunPolicy
  ) -> Bool {
    if current.isEnabled && !incoming.isEnabled { return true }
    if current.defaultRule.isEnabled && !incoming.defaultRule.isEnabled { return true }
    if let curHours = current.defaultRule.minimumSeedHours {
      let incHours = incoming.defaultRule.minimumSeedHours ?? 0
      if incHours < curHours { return true }
    }
    if let curRatio = current.defaultRule.targetRatio {
      let incRatio = incoming.defaultRule.targetRatio ?? 0
      if incRatio < curRatio { return true }
    }
    if current.defaultRule.conditionMode == .both && incoming.defaultRule.conditionMode == .either {
      return true
    }
    for currentOverride in current.trackerOverrides {
      guard
        let matching = incoming.trackerOverrides.first(where: {
          $0.trackerHost == currentOverride.trackerHost
        })
      else {
        return true
      }
      if currentOverride.rule.isEnabled && !matching.rule.isEnabled { return true }
      if let curHours = currentOverride.rule.minimumSeedHours,
        (matching.rule.minimumSeedHours ?? 0) < curHours
      {
        return true
      }
      if let curRatio = currentOverride.rule.targetRatio,
        (matching.rule.targetRatio ?? 0) < curRatio
      {
        return true
      }
    }
    return false
  }

  private static func detectFolderWarnings(
    payload: SettingsBackupPayload,
    homeDirectoryPath: String,
    fileManager: FileManager
  ) -> [RestoredFolderWarning] {
    var warnings: [RestoredFolderWarning] = []
    let normalizedHome =
      homeDirectoryPath.hasSuffix("/")
      ? String(homeDirectoryPath.dropLast())
      : homeDirectoryPath

    func inspectPath(_ rawPath: String, sourceLabel: String, idPrefix: String) {
      let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return }

      if let homeMatch = extractUsersHomePrefix(from: trimmed), homeMatch != normalizedHome {
        warnings.append(
          RestoredFolderWarning(
            id: "\(idPrefix):home:\(trimmed)",
            kind: .differentHomeFolder,
            sourceLabel: sourceLabel,
            path: trimmed
          )
        )
      }

      let expanded = (trimmed as NSString).expandingTildeInPath
      let url = URL(fileURLWithPath: expanded, isDirectory: true)
      if let _ = SettingsBackupStorage.detectUnmountedVolumeName(for: url, fileManager: fileManager)
      {
        warnings.append(
          RestoredFolderWarning(
            id: "\(idPrefix):mount:\(trimmed)",
            kind: .unmountedVolume,
            sourceLabel: sourceLabel,
            path: trimmed
          )
        )
      } else if expanded.hasPrefix("/") && !fileManager.fileExists(atPath: expanded) {
        warnings.append(
          RestoredFolderWarning(
            id: "\(idPrefix):missing:\(trimmed)",
            kind: .missingLocalFolder,
            sourceLabel: sourceLabel,
            path: trimmed
          )
        )
      }
    }

    if !payload.watchFolder.folderPath.isEmpty {
      inspectPath(
        payload.watchFolder.folderPath,
        sourceLabel: L10n.string("Watch Folder"),
        idPrefix: "watchFolder"
      )
    }

    for profile in payload.serverProfiles {
      for preset in profile.downloadDirPresets
      where profile.host == "127.0.0.1"
        || profile.host == "localhost"
      {
        inspectPath(preset, sourceLabel: profile.name, idPrefix: "preset:\(profile.id.uuidString)")
      }
      for mapping in profile.remotePathMappings {
        inspectPath(
          mapping.localMountPrefix,
          sourceLabel: profile.name,
          idPrefix: "mount:\(mapping.id.uuidString)"
        )
      }
    }

    return warnings
  }

  private static func extractUsersHomePrefix(from path: String) -> String? {
    guard path.hasPrefix("/Users/") else { return nil }
    let parts = path.split(separator: "/", omittingEmptySubsequences: true)
    guard parts.count >= 2, parts[0] == "Users" else { return nil }
    return "/Users/\(parts[1])"
  }

  private static func profilesEffectivelyMatch(
    _ backup: BackupServerProfile,
    _ local: ServerProfile
  ) -> Bool {
    backup.toServerProfile(withID: local.id) == local.withoutPassword()
  }

  private static func rssFeedsEffectivelyMatch(
    _ backup: BackupRSSFeed,
    _ local: RSSFeed
  ) -> Bool {
    backup.name == local.name
      && SensitiveTextRedactor.redactTrackerURL(backup.redactedURLPreview)
        == SensitiveTextRedactor.redactTrackerURL(local.redactedURLPreview)
      && backup.pollIntervalMinutes == local.pollIntervalMinutes
      && backup.isEnabled == local.isEnabled
      && backup.rules == local.rules
  }
}

extension ServerProfile {
  fileprivate func withoutPassword() -> ServerProfile {
    var copy = self
    copy.password = ""
    return copy
  }
}
