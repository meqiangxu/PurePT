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
  /// Category of settings shown in the preview.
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

  /// Returns only warnings for settings the user has chosen to import.
  public func applicableWarnings(for choices: [String: RestoreConflictChoice])
    -> [SafetyWeakeningWarning]
  {
    safetyWeakenings.filter { warning in
      let key =
        warning.id.hasPrefix("weak:watch")
        ? "watchFolder" : warning.id.replacingOccurrences(of: "weak:", with: "policy:")
      let conflict = diffItems.contains { $0.id == key && $0.status == .conflicting }
      return !conflict || choices[key] != .keepLocal
    }
  }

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
  /// Restored site profiles, or `nil` to keep the local profiles.
  public let finalTrackerProfiles: [TrackerProfile]?
  /// Whether applying `finalTrackerProfiles` replaces unreadable saved tracker profiles.
  public let replacesUnreadableTrackerProfiles: Bool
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
  /// Merged incoming-to-effective RSS feed UUID mappings to persist for future restores.
  public let finalRestoredRSSFeedIDMap: [UUID: UUID]

  /// Creates a resolved restore plan.
  public init(
    expectedLocalFingerprint: String,
    finalProfiles: [ServerProfile],
    finalSelectedProfileID: UUID?,
    finalPTSafeModeEnabled: Bool,
    finalHitAndRunPolicy: HitAndRunPolicy,
    finalTrackerProfiles: [TrackerProfile]? = nil,
    replacesUnreadableTrackerProfiles: Bool = false,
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
    rssFeedIDRemap: [UUID: UUID],
    finalRestoredRSSFeedIDMap: [UUID: UUID] = [:]
  ) {
    self.expectedLocalFingerprint = expectedLocalFingerprint
    self.finalProfiles = finalProfiles
    self.finalSelectedProfileID = finalSelectedProfileID
    self.finalPTSafeModeEnabled = finalPTSafeModeEnabled
    self.finalHitAndRunPolicy = finalHitAndRunPolicy
    self.finalTrackerProfiles = finalTrackerProfiles
    self.replacesUnreadableTrackerProfiles = replacesUnreadableTrackerProfiles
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
    self.finalRestoredRSSFeedIDMap = finalRestoredRSSFeedIDMap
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
    _ = try validateAndPrepareProfiles(payload)
  }

  private static func prepareTrackers(
    _ payload: SettingsBackupPayload, servers: [ServerProfile], remap: [UUID: UUID] = [:]
  ) throws -> [TrackerProfile]? {
    guard let trackers = try BackupSiteDefaultEntry.trackers(in: payload.siteDefaults) else {
      return nil
    }
    let restored = TrackerProfileRestoreAdapter.prepareRestore(
      archiveSection: TrackerProfilesArchiveSection(
        trackerProfiles: trackers, hitAndRunPolicy: payload.hitAndRunPolicy),
      existingProfiles: [], existingHitAndRunPolicy: HitAndRunPolicy(),
      availableServers: servers, serverIDMap: remap)
    guard restored.duplicateHostConflicts.isEmpty else {
      throw SettingsBackupError.validationFailed("Ambiguous tracker profiles in backup.")
    }
    return restored.profiles
  }

  private static func validateAndPrepareProfiles(
    _ payload: SettingsBackupPayload
  ) throws -> [TrackerProfile]? {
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
    for profile in payload.serverProfiles {
      if let alternatives = profile.alternativeEndpoints {
        let altIDs = alternatives.map(\.id)
        if Set(altIDs).count != altIDs.count {
          throw SettingsBackupError.validationFailed(
            "Duplicate alternative endpoint IDs in backup.")
        }
      }
    }
    let feedIDs = payload.rssFeeds.map(\.id)
    if Set(feedIDs).count != feedIDs.count {
      throw SettingsBackupError.validationFailed("Duplicate RSS feed IDs in backup.")
    }
    let channelIDs = payload.pushNotifications.channels.map(\.id)
    guard Set(channelIDs).count == channelIDs.count,
      Set(payload.pushNotifications.channelIDsRequiringSecrets).isSubset(of: channelIDs),
      ["openAddSheet", "autoAdd"].contains(payload.watchFolder.importMode),
      payload.rssFeeds.allSatisfy({ Set($0.rules.map(\.id)).count == $0.rules.count })
    else { throw SettingsBackupError.validationFailed("Invalid channel, rule or watch settings.") }
    for (id, destination) in payload.watchFolder.discoveredDestinations ?? [:] {
      guard let server = payload.serverProfiles.first(where: { $0.id == id }),
        server.engine == destination.engine, server.normalizedEndpointKey == destination.endpoint
      else { throw SettingsBackupError.validationFailed("Invalid watch folder destination.") }
    }
    for item in payload.credentialsRequiringReentry {
      let ids: [UUID]
      switch item.kind {
      case .serverPassword: ids = profileIDs
      case .rssFeedURL: ids = feedIDs
      case .pushChannelSecret: ids = channelIDs
      }
      guard ids.contains(item.targetID) else {
        throw SettingsBackupError.validationFailed("Unknown credential reference.")
      }
    }
    if let selectedID = payload.selectedProfileID,
      !profileIDs.contains(selectedID)
    {
      throw SettingsBackupError.validationFailed("Selected profile ID does not exist in backup.")
    }
    return try prepareTrackers(
      payload, servers: payload.serverProfiles.map { $0.toServerProfile() })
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
    // Show the routing holds that the import will apply, even if the archive
    // has the same raw profile fields as a locally approved destination.
    let incoming = try validateAndPrepareProfiles(payload)
    _ = try runIsolatedRehearsal(payload: payload)
    let recoveringUnreadable = liveSnapshot.hasUnreadableTrackerProfiles
    if recoveringUnreadable {
      guard incoming != nil || payload.siteDefaults == [] else {
        throw SettingsBackupError.incompleteOrCorruptSource(
          L10n.string(
            "This backup does not contain tracker profiles to replace the unreadable data."
          )
        )
      }
    }
    let localTrackers = try BackupSiteDefaultEntry.trackers(in: liveSnapshot.siteDefaults) ?? []
    // Import linked profiles and the overrides they reference as a single choice.
    // A legacy backup must not detach locally configured tracker profiles.
    let keepLocal = !recoveringUnreadable && incoming == nil && !localTrackers.isEmpty
    let localRules = TrackerProfilesArchiveSection(
      trackerProfiles: localTrackers, hitAndRunPolicy: liveSnapshot.hitAndRunPolicy)
    let incomingRules =
      keepLocal
      ? localRules
      : TrackerProfilesArchiveSection(
        trackerProfiles: incoming ?? [], hitAndRunPolicy: payload.hitAndRunPolicy)
    let diffItems = buildDiffItems(
      payload: payload, liveSnapshot: liveSnapshot, localRules: localRules,
      incomingRules: incomingRules)
    let nextTrackers = incomingRules.trackerProfiles ?? []
    let linksChanged =
      (recoveringUnreadable
        && liveSnapshot.hitAndRunPolicy.trackerOverrides.contains { $0.rule.hasActiveTargets })
      || (localTrackers.contains { $0.linkedHitAndRunOverrideID != nil }
        && (localTrackers.map(\.hostRules) != nextTrackers.map(\.hostRules)
          || localTrackers.map(\.linkedHitAndRunOverrideID)
            != nextTrackers.map(\.linkedHitAndRunOverrideID)
          || localTrackers.contains { profile in
            guard let id = profile.linkedHitAndRunOverrideID else { return false }
            let oldRule = localRules.hitAndRunPolicy?.trackerOverrides.first { $0.id == id }
            let newRule = incomingRules.hitAndRunPolicy?.trackerOverrides.first { $0.id == id }
            return oldRule != newRule
          }))
    let safetyWeakenings = detectSafetyWeakenings(
      payload: payload, liveSnapshot: liveSnapshot, preserveRules: keepLocal,
      linksChanged: linksChanged)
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
      credentialsRequiringReentry: deduplicatedCredentialItems(payload.credentialsRequiringReentry),
      generatedAt: now
    )
  }

  private static func deduplicatedCredentialItems(
    _ items: [CredentialReentryItem]
  ) -> [CredentialReentryItem] {
    var seenIDs = Set<String>()
    return items.filter { seenIDs.insert($0.id).inserted }
  }

  /// Resolves user conflict choices and safety acknowledgements into a commit-ready plan.
  public static func resolveRestorePlan(
    preview: SettingsRestorePreview,
    conflictChoices: [String: RestoreConflictChoice],
    acknowledgedWeakeningIDs: Set<String>,
    reservedProfileIDs: Set<UUID> = [],
    reservedFeedIDs: Set<UUID> = [],
    now: Date = Date()
  ) throws -> SettingsRestorePlan {
    let unresolvedConflicts = preview.diffItems.filter {
      item in
      guard item.status == .conflicting else { return false }
      guard let choice = conflictChoices[item.id] else { return true }
      return !item.availableChoices.contains(choice)
    }.map(\.id)
    guard unresolvedConflicts.isEmpty else {
      throw SettingsBackupError.unresolvedConflicts(unresolvedConflicts)
    }

    let unacknowledged = preview.applicableWarnings(for: conflictChoices).filter {
      !acknowledgedWeakeningIDs.contains($0.id)
    }.map(\.id)
    guard unacknowledged.isEmpty else {
      throw SettingsBackupError.unacknowledgedSafetyWeakenings(unacknowledged)
    }

    let live = preview.liveSnapshot
    let payload = preview.payload

    // 1. Resolve server profiles and build UUID remap map.
    // A live row with its own incoming identity is not a prior remapped copy.
    let incomingProfileIDs = Set(payload.serverProfiles.map(\.id))
    var finalProfiles = live.serverProfiles
    var profileIDRemap: [UUID: UUID] = [:]
    let reentryServerIDs = Set(
      payload.credentialsRequiringReentry
        .filter { $0.kind == .serverPassword }
        .map(\.targetID)
    )
    let reentryPushChannelIDs = Set(
      payload.credentialsRequiringReentry
        .filter { $0.kind == .pushChannelSecret }
        .map(\.targetID)
    )
    var heldProfileIDs = Set<UUID>()
    var credentialItems: [CredentialReentryItem] = []
    var seenCredentialIDs = Set<String>()
    func appendCredentialItem(_ item: CredentialReentryItem) {
      if seenCredentialIDs.insert(item.id).inserted {
        credentialItems.append(item)
      }
    }

    for backupProfile in payload.serverProfiles {
      let diffID = "profile:\(backupProfile.id.uuidString)"
      if let localIndex = finalProfiles.firstIndex(where: { $0.id == backupProfile.id }) {
        let localProfile = finalProfiles[localIndex]
        if profilesEffectivelyMatch(backupProfile, localProfile) {
          profileIDRemap[backupProfile.id] = localProfile.id
        } else {
          let choice = conflictChoices[diffID] ?? .keepLocal
          let isCollision =
            !backupProfile.matchesRestoreEndpoint(localProfile)
          if isCollision && choice == .useBackup {
            throw SettingsBackupError.validationFailed(
              "Cannot overwrite a colliding server profile endpoint in place."
            )
          }
          switch choice {
          case .keepLocal:
            profileIDRemap[backupProfile.id] = localProfile.id
          case .useBackup:
            let updated = backupProfile.toServerProfile(
              withID: localProfile.id,
              requireEndpointReview: true
            )
            finalProfiles[localIndex] = updated
            profileIDRemap[backupProfile.id] = localProfile.id
            heldProfileIDs.insert(localProfile.id)
            if backupProfile.hadStoredCredential || reentryServerIDs.contains(backupProfile.id) {
              appendCredentialItem(
                CredentialReentryItem(
                  kind: .serverPassword,
                  targetID: localProfile.id,
                  displayName: updated.name
                )
              )
            }
          case .keepBothRemapped:
            if let prior = live.serverProfiles.first(where: {
              !incomingProfileIDs.contains($0.id) && !profileIDRemap.values.contains($0.id)
                && profilesEffectivelyMatch(backupProfile, $0)
            }) {
              profileIDRemap[backupProfile.id] = prior.id
              continue
            }
            let remappedID = UUID()
            let added = backupProfile.toServerProfile(
              withID: remappedID,
              requireEndpointReview: true
            )
            finalProfiles.append(added)
            profileIDRemap[backupProfile.id] = remappedID
            heldProfileIDs.insert(remappedID)
            if backupProfile.hadStoredCredential || reentryServerIDs.contains(backupProfile.id) {
              appendCredentialItem(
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
        let reserved = reservedProfileIDs.contains(backupProfile.id)
        if reserved,
          let prior = live.serverProfiles.first(where: {
            !incomingProfileIDs.contains($0.id) && !profileIDRemap.values.contains($0.id)
              && profilesEffectivelyMatch(backupProfile, $0)
          })
        {
          profileIDRemap[backupProfile.id] = prior.id
          continue
        }
        let added = backupProfile.toServerProfile(
          withID: reserved ? UUID() : nil,
          requireEndpointReview: true
        )
        finalProfiles.append(added)
        profileIDRemap[backupProfile.id] = added.id
        heldProfileIDs.insert(added.id)
        if backupProfile.hadStoredCredential || reentryServerIDs.contains(backupProfile.id) {
          appendCredentialItem(
            CredentialReentryItem(
              kind: .serverPassword,
              targetID: added.id,
              displayName: added.name
            )
          )
        }
      }
    }

    if finalProfiles.isEmpty {
      // No saved server exists on either side; hold the synthetic fallback
      // Local Mac profile until the user explicitly configures or approves it.
      heldProfileIDs.insert(ServerProfile.defaultLocal.id)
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

    // 2. Resolve RSS feeds (never silently merge unrelated cross-ID redacted matches;
    // always hold & reset baseline on restored/remapped feeds).
    let incomingFeedIDs = Set(payload.rssFeeds.map(\.id))
    let priorFeedMatches = resolvePriorRSSFeedMatches(
      payload.rssFeeds, local: live.rssFeeds, priorMap: live.restoredRSSFeedIDMap
    )
    let ambiguousFeedMatches = ambiguousRSSFeedMatches(
      payload.rssFeeds, local: live.rssFeeds, priorMatches: priorFeedMatches
    )
    var finalRSSFeeds = live.rssFeeds
    var rssFeedIDRemap: [UUID: UUID] = [:]
    var finalRestoredRSSFeedIDMap = live.restoredRSSFeedIDMap
    var heldRSSFeedIDs = Set<UUID>()
    var reusedPriorFeedIDs = Set<UUID>()
    let reservedPriorTargets = Set(priorFeedMatches.values)

    func appendRemappedFeed(_ backupFeed: BackupRSSFeed) {
      let remappedID = UUID()
      let added = backupFeed.toRSSFeed(withID: remappedID)
      finalRSSFeeds.append(added)
      rssFeedIDRemap[backupFeed.id] = remappedID
      finalRestoredRSSFeedIDMap[backupFeed.id] = remappedID
      heldRSSFeedIDs.insert(remappedID)
      appendCredentialItem(
        CredentialReentryItem(
          kind: .rssFeedURL,
          targetID: remappedID,
          displayName: added.name
        )
      )
    }

    func resolveRSSConflict(
      backupFeed: BackupRSSFeed,
      localIndex: Int,
      allowPriorReuse: Bool
    ) throws {
      let diffID = "rss:\(backupFeed.id.uuidString)"
      let localFeed = finalRSSFeeds[localIndex]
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
        appendCredentialItem(
          CredentialReentryItem(
            kind: .rssFeedURL,
            targetID: localFeed.id,
            displayName: updated.name
          )
        )
      case .keepBothRemapped:
        if allowPriorReuse,
          let mappedID = live.restoredRSSFeedIDMap[backupFeed.id],
          let prior = live.rssFeeds.first(where: {
            $0.id == mappedID && !incomingFeedIDs.contains($0.id)
              && !reservedPriorTargets.contains($0.id)
              && !reusedPriorFeedIDs.contains($0.id)
              && rssFeedsEffectivelyMatch(backupFeed, $0)
          })
        {
          reusedPriorFeedIDs.insert(prior.id)
          rssFeedIDRemap[backupFeed.id] = prior.id
          finalRestoredRSSFeedIDMap[backupFeed.id] = prior.id
          return
        }
        appendRemappedFeed(backupFeed)
      }
    }

    let sortedIncomingFeeds = payload.rssFeeds.sorted { $0.id.uuidString < $1.id.uuidString }
    for backupFeed in sortedIncomingFeeds {
      let diffID = "rss:\(backupFeed.id.uuidString)"
      if let localIndex = finalRSSFeeds.firstIndex(where: { $0.id == backupFeed.id }) {
        if rssFeedsEffectivelyMatch(backupFeed, finalRSSFeeds[localIndex]) {
          rssFeedIDRemap[backupFeed.id] = backupFeed.id
        } else {
          try resolveRSSConflict(
            backupFeed: backupFeed, localIndex: localIndex, allowPriorReuse: true
          )
        }
      } else if let priorID = priorFeedMatches[backupFeed.id],
        let priorIndex = finalRSSFeeds.firstIndex(where: { $0.id == priorID })
      {
        if rssFeedsEffectivelyMatch(backupFeed, finalRSSFeeds[priorIndex]) {
          rssFeedIDRemap[backupFeed.id] = priorID
          finalRestoredRSSFeedIDMap[backupFeed.id] = priorID
        } else {
          try resolveRSSConflict(
            backupFeed: backupFeed, localIndex: priorIndex, allowPriorReuse: false
          )
        }
      } else if let ambiguousID = ambiguousFeedMatches[backupFeed.id] {
        let choice = conflictChoices[diffID] ?? .keepLocal
        if choice == .useBackup {
          throw SettingsBackupError.validationFailed(
            "Cannot overwrite an ambiguous RSS feed in place."
          )
        }
        switch choice {
        case .keepLocal:
          rssFeedIDRemap[backupFeed.id] = ambiguousID
        case .keepBothRemapped:
          appendRemappedFeed(backupFeed)
        case .useBackup:
          break
        }
      } else {
        let isReserved = reservedFeedIDs.contains(backupFeed.id)
        let added = backupFeed.toRSSFeed(withID: isReserved ? UUID() : nil)
        finalRSSFeeds.append(added)
        rssFeedIDRemap[backupFeed.id] = added.id
        if isReserved {
          finalRestoredRSSFeedIDMap[backupFeed.id] = added.id
        }
        heldRSSFeedIDs.insert(added.id)
        appendCredentialItem(
          CredentialReentryItem(
            kind: .rssFeedURL,
            targetID: added.id,
            displayName: added.name
          )
        )
      }
    }

    let liveRSSFeedIDs = Set(finalRSSFeeds.map(\.id))
    finalRestoredRSSFeedIDMap = finalRestoredRSSFeedIDMap.filter {
      liveRSSFeedIDs.contains($0.value)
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
    let importRules = shouldUseBackup(id: "policy:hitAndRun")
    let finalHitAndRunPolicy = importRules ? payload.hitAndRunPolicy : live.hitAndRunPolicy
    let finalTrackers: [TrackerProfile]?
    if importRules {
      if let prepared = try prepareTrackers(payload, servers: finalProfiles, remap: profileIDRemap)
      {
        finalTrackers = prepared
      } else if live.hasUnreadableTrackerProfiles && payload.siteDefaults == [] {
        finalTrackers = []
      } else {
        finalTrackers = nil
      }
    } else {
      finalTrackers = nil
    }
    if live.hasUnreadableTrackerProfiles && finalTrackers == nil {
      throw SettingsBackupError.validationFailed(
        L10n.string("Cannot keep unreadable local tracker profiles during recovery restore.")
      )
    }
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
          guard let newID = profileIDRemap[oldID],
            let target = finalProfiles.first(where: { $0.id == newID }),
            target.engine == dest.engine, target.normalizedEndpointKey == dest.endpoint
          else { continue }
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
    var heldPushChannelIDs = Set<UUID>()
    if useBackupPush {
      let liveChannelsByID = Dictionary(
        live.pushNotifications.channels.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      let secretChannelSet = Set(payload.pushNotifications.channelIDsRequiringSecrets)
      for channel in payload.pushNotifications.channels
      where liveChannelsByID[channel.id] != channel
        || secretChannelSet.contains(channel.id)
        || reentryPushChannelIDs.contains(channel.id)
      {
        // Hold every restored channel whose metadata changed, is absent locally,
        // had a secret at backup time, or failed secret inspection during capture
        // so it cannot silently reuse an existing or orphaned Keychain item.
        heldPushChannelIDs.insert(channel.id)
        appendCredentialItem(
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
      heldPushChannelIDs: heldPushChannelIDs,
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
      finalTrackerProfiles: finalTrackers,
      replacesUnreadableTrackerProfiles: live.hasUnreadableTrackerProfiles,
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
      rssFeedIDRemap: rssFeedIDRemap,
      finalRestoredRSSFeedIDMap: finalRestoredRSSFeedIDMap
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
      lock.withLock { () -> Void in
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

    let credentialStore = InMemoryCredentialStore()
    let profileStore = PurePTStore(userDefaults: defaults, credentialStore: credentialStore)
    let rssStore = RSSFeedStore(
      userDefaults: defaults,
      userDefaultsKey: "PurePT.rssFeeds",
      credentialStore: credentialStore,
      fileURL: nil
    )

    let profiles = payload.serverProfiles.map { $0.toServerProfile() }
    try profileStore.saveProfiles(profiles)
    if let selectedID = payload.selectedProfileID {
      profileStore.setSelectedProfileID(selectedID)
    }
    profileStore.setPTSafeModeEnabled(payload.ptSafeModeEnabled)
    try profileStore.saveHitAndRunPolicy(payload.hitAndRunPolicy)
    let trackers = try BackupSiteDefaultEntry.trackers(in: payload.siteDefaults)
    if let trackers { try profileStore.saveTrackerProfiles(trackers) }

    let feeds = payload.rssFeeds.map { $0.toRSSFeed() }
    try rssStore.saveFeeds(feeds)
    try rssStore.flush()

    let reloadedProfiles = try profileStore.inspectPersistedProfilesReadOnly()
    let loadedProfiles: [ServerProfile]
    switch reloadedProfiles {
    case .empty: loadedProfiles = []
    case .loaded(let list, _): loadedProfiles = list
    }
    guard loadedProfiles == profiles, rssStore.loadFeeds() == feeds,
      profileStore.selectedProfileID() == payload.selectedProfileID,
      try profileStore.loadTrackerProfilesStrict() == trackers,
      try profileStore.inspectHitAndRunPolicyReadOnly() == payload.hitAndRunPolicy
    else {
      throw SettingsBackupError.validationFailed("Rehearsal record count mismatch.")
    }
    return true
  }

  private static func buildDiffItems(
    payload: SettingsBackupPayload,
    liveSnapshot: LiveSettingsSnapshot,
    localRules: TrackerProfilesArchiveSection,
    incomingRules: TrackerProfilesArchiveSection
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
          let isCollision = !backupProfile.matchesRestoreEndpoint(local)
          let safeLocal = BackupServerProfile(
            from: local,
            hadStoredCredential: liveSnapshot.profileIDsWithCredentials.contains(local.id))
          let detail = fieldChanges(safeLocal, backupProfile)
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

    let priorFeedMatches = resolvePriorRSSFeedMatches(
      payload.rssFeeds, local: liveSnapshot.rssFeeds, priorMap: liveSnapshot.restoredRSSFeedIDMap
    )
    let ambiguousFeedMatches = ambiguousRSSFeedMatches(
      payload.rssFeeds, local: liveSnapshot.rssFeeds, priorMatches: priorFeedMatches
    )
    for backupFeed in payload.rssFeeds {
      let id = "rss:\(backupFeed.id.uuidString)"
      if let local = liveSnapshot.rssFeeds.first(where: { $0.id == backupFeed.id }) {
        appendRSSComparisonDiff(
          items: &items, id: id, backupFeed: backupFeed, local: local, liveSnapshot: liveSnapshot
        )
      } else if let priorID = priorFeedMatches[backupFeed.id],
        let priorLocal = liveSnapshot.rssFeeds.first(where: { $0.id == priorID })
      {
        appendRSSComparisonDiff(
          items: &items,
          id: id,
          backupFeed: backupFeed,
          local: priorLocal,
          liveSnapshot: liveSnapshot
        )
      } else if ambiguousFeedMatches[backupFeed.id] != nil {
        let detail =
          L10n.string(
            "Matches an existing subscription by redacted details only (different ID). Passkeys "
              + "are hidden; choose Keep Local if it is the same account or Keep Both to add it."
          ) + "\n" + SensitiveTextRedactor.redactTrackerURL(backupFeed.redactedURLPreview)
        items.append(
          RestoreDiffItem(
            id: id,
            category: "rssFeed",
            title: backupFeed.name,
            detail: detail,
            status: .conflicting,
            availableChoices: [.keepLocal, .keepBothRemapped]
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

    func isSectionClean<T: Equatable>(
      id: String,
      local: T,
      defaultValue: T
    ) -> Bool {
      guard liveSnapshot.serverProfiles.isEmpty, local == defaultValue else { return false }
      if let persistedSectionIDs = liveSnapshot.persistedSectionIDs {
        return !persistedSectionIDs.contains(id)
      }
      return true
    }

    appendScalarDiff(
      items: &items,
      id: "policy:ptSafeMode",
      category: "policy",
      title: L10n.string("PT Safe Mode"),
      local: liveSnapshot.ptSafeModeEnabled, incoming: payload.ptSafeModeEnabled,
      isClean: isSectionClean(
        id: "policy:ptSafeMode",
        local: liveSnapshot.ptSafeModeEnabled,
        defaultValue: true
      )
    )
    appendScalarDiff(
      items: &items,
      id: "policy:confirmBeforeDelete",
      category: "policy",
      title: L10n.string("Confirm Before Delete"),
      local: liveSnapshot.confirmBeforeDelete, incoming: payload.confirmBeforeDelete,
      isClean: isSectionClean(
        id: "policy:confirmBeforeDelete",
        local: liveSnapshot.confirmBeforeDelete,
        defaultValue: true
      )
    )
    if liveSnapshot.hasUnreadableTrackerProfiles {
      let recoveryNote = L10n.string(
        "Unreadable saved tracker profiles will be preserved before restoring the backup."
      )
      let changes = fieldChanges(localRules, incomingRules)
      let detail = changes.isEmpty ? recoveryNote : "\(recoveryNote)\n\(changes)"
      items.append(
        RestoreDiffItem(
          id: "policy:hitAndRun",
          category: "policy",
          title: L10n.string("Hit & Run Policy and Tracker Profiles"),
          detail: detail,
          status: .conflicting,
          availableChoices: [.useBackup]
        )
      )
    } else {
      appendScalarDiff(
        items: &items,
        id: "policy:hitAndRun",
        category: "policy",
        title: L10n.string("Hit & Run Policy and Tracker Profiles"),
        local: localRules, incoming: incomingRules,
        isClean: isSectionClean(
          id: "policy:hitAndRun",
          local: localRules,
          defaultValue: TrackerProfilesArchiveSection(
            trackerProfiles: [],
            hitAndRunPolicy: HitAndRunPolicy()
          )
        )
      )
    }
    appendScalarDiff(
      items: &items,
      id: "policy:trackerQuota",
      category: "policy",
      title: L10n.string("Tracker Quota Alerts"),
      local: liveSnapshot.trackerQuotaAlertPolicy, incoming: payload.trackerQuotaAlertPolicy,
      isClean: isSectionClean(
        id: "policy:trackerQuota",
        local: liveSnapshot.trackerQuotaAlertPolicy,
        defaultValue: TrackerQuotaAlertPolicy()
      )
    )
    appendScalarDiff(
      items: &items,
      id: "policy:reclaimCriteria",
      category: "policy",
      title: L10n.string("Disk Reclaimer Criteria"),
      local: liveSnapshot.reclaimCriteria, incoming: payload.reclaimCriteria,
      isClean: isSectionClean(
        id: "policy:reclaimCriteria",
        local: liveSnapshot.reclaimCriteria,
        defaultValue: ReclaimCriteria()
      )
    )
    appendScalarDiff(
      items: &items,
      id: "watchFolder",
      category: "automation",
      title: L10n.string("Watch Folder"),
      local: liveSnapshot.watchFolder, incoming: payload.watchFolder,
      isClean: isSectionClean(
        id: "watchFolder",
        local: liveSnapshot.watchFolder,
        defaultValue: BackupWatchFolderSettings()
      )
    )
    appendScalarDiff(
      items: &items,
      id: "notifications",
      category: "notifications",
      title: L10n.string("macOS Notifications"),
      local: liveSnapshot.notifications, incoming: payload.notifications,
      isClean: isSectionClean(
        id: "notifications",
        local: liveSnapshot.notifications,
        defaultValue: NotificationSettings()
      )
    )
    appendScalarDiff(
      items: &items,
      id: "pushNotifications",
      category: "notifications",
      title: L10n.string("Push Notification Channels"),
      local: liveSnapshot.pushNotifications,
      incoming: payload.pushNotifications.toPushNotificationSettings(),
      isClean: isSectionClean(
        id: "pushNotifications",
        local: liveSnapshot.pushNotifications,
        defaultValue: PushNotificationSettings()
      )
    )
    appendScalarDiff(
      items: &items,
      id: "generalPreferences",
      category: "preferences",
      title: L10n.string("General Preferences"),
      local: liveSnapshot.generalPreferences, incoming: payload.generalPreferences,
      isClean: isSectionClean(
        id: "generalPreferences",
        local: liveSnapshot.generalPreferences,
        defaultValue: BackupGeneralPreferences()
      )
    )

    if let siteDefaults = payload.siteDefaults, !siteDefaults.isEmpty {
      for entry in siteDefaults where entry.key != BackupSiteDefaultEntry.trackerKey {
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

  // Compare only allowlisted metadata. Never render credentials or a raw defaults domain.
  private static func fieldChanges<T: Encodable>(_ local: T, _ incoming: T) -> String {
    func fields(_ value: T) -> [String: String] {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      guard let data = try? encoder.encode(value),
        let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
      else { return [:] }
      var result: [String: String] = [:]
      func visit(_ object: Any, path: String) {
        if let dict = object as? [String: Any] {
          for (key, child) in dict {
            visit(child, path: path.isEmpty ? key : "\(path).\(key)")
          }
        } else if let array = object as? [Any] {
          for (index, child) in array.enumerated() {
            visit(child, path: "\(path)[\(index + 1)]")
          }
        } else if let number = object as? NSNumber,
          CFGetTypeID(number) == CFBooleanGetTypeID()
        {
          result[path] = number.boolValue ? L10n.string("On") : L10n.string("Off")
        } else {
          var text = String(describing: object)
          if path.hasSuffix(".endpoint") { text = String(text.prefix { $0 != "?" }) }
          result[path] = SensitiveTextRedactor.redactSensitiveText(text)
        }
      }
      visit(json, path: "")
      return result
    }
    let before = fields(local)
    let after = fields(incoming)
    return Set(before.keys).union(after.keys).sorted().compactMap { key -> String? in
      guard before[key] != after[key] else { return nil }
      let change = "\(before[key] ?? "—") → \(after[key] ?? "—")"
      return key.isEmpty ? change : "\(key)  \(change)"
    }.joined(separator: "\n")
  }

  private static func appendScalarDiff<T: Encodable & Equatable>(
    items: inout [RestoreDiffItem],
    id: String,
    category: String,
    title: String,
    local: T, incoming: T,
    isClean: Bool
  ) {
    if local == incoming {
      items.append(
        RestoreDiffItem(id: id, category: category, title: title, detail: "", status: .matched))
    } else if isClean {
      items.append(
        RestoreDiffItem(
          id: id, category: category, title: title, detail: fieldChanges(local, incoming),
          status: .new))
    } else {
      items.append(
        RestoreDiffItem(
          id: id,
          category: category,
          title: title,
          detail: fieldChanges(local, incoming),
          status: .conflicting,
          availableChoices: [.keepLocal, .useBackup]
        )
      )
    }
  }

  private static func detectSafetyWeakenings(
    payload: SettingsBackupPayload,
    liveSnapshot: LiveSettingsSnapshot,
    preserveRules: Bool,
    linksChanged: Bool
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

    if !preserveRules,
      linksChanged
        || isHitAndRunPolicyWeaker(
          incoming: payload.hitAndRunPolicy, than: liveSnapshot.hitAndRunPolicy)
    {
      warnings.append(
        SafetyWeakeningWarning(
          id: "weak:hitAndRun",
          title: L10n.string("Hit & Run protection would be weakened"),
          detail: linksChanged
            ? L10n.string("Restoring tracker profiles may change which aliases are protected.")
            : L10n.string(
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
    if !current.privateTorrentsOnly && incoming.privateTorrentsOnly { return true }
    if current.confirmBeforePausingProtected && !incoming.confirmBeforePausingProtected {
      return true
    }
    if !current.allowExternalPauseOfProtected && incoming.allowExternalPauseOfProtected {
      return true
    }
    func weaker(_ next: HitAndRunRule, than old: HitAndRunRule) -> Bool {
      guard old.hasActiveTargets else { return false }
      return !next.hasActiveTargets
        || (next.minimumSeedHours ?? 0) < (old.minimumSeedHours ?? 0)
        || (next.targetRatio ?? 0) < (old.targetRatio ?? 0)
        || (old.conditionMode == .both && next.conditionMode == .either)
        || (next.conditionMode == .either && next.hasBothTargets && !old.hasBothTargets)
    }
    if weaker(incoming.defaultRule, than: current.defaultRule) { return true }
    let hosts = Set((current.trackerOverrides + incoming.trackerOverrides).map(\.trackerHost))
    return hosts.contains { host in
      let old = current.matchedOverride(for: [host])?.rule
      let next = incoming.matchedOverride(for: [host])?.rule
      // Overrides also apply to public torrents that the default can exclude.
      if incoming.privateTorrentsOnly, old?.hasActiveTargets == true, next == nil {
        return true
      }
      return weaker(next ?? incoming.defaultRule, than: old ?? current.defaultRule)
    }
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
    var normalizedLocal = local.withoutPassword()
    normalizedLocal.activeEndpointID = nil
    normalizedLocal.alternativeEndpoints = normalizedLocal.alternativeEndpoints.map {
      $0.requiringReview()
    }
    var normalizedBackup = backup.toServerProfile(
      withID: local.id,
      requireEndpointReview: true
    )
    normalizedBackup.activeEndpointID = nil
    return normalizedBackup == normalizedLocal
  }

  private static func appendRSSComparisonDiff(
    items: inout [RestoreDiffItem],
    id: String,
    backupFeed: BackupRSSFeed,
    local: RSSFeed,
    liveSnapshot: LiveSettingsSnapshot
  ) {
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
      return
    }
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
        detail: fieldChanges(
          BackupRSSFeed(
            from: local,
            hadStoredFeedURL: liveSnapshot.rssFeedIDsWithURLs.contains(local.id)
          ),
          backupFeed),
        status: .conflicting,
        availableChoices: choices
      )
    )
  }

  // Match incoming feeds missing locally by ID only through a persisted prior restore mapping.
  // Both the preview and the commit must compute the exact same deterministic mapping.
  private static func resolvePriorRSSFeedMatches(
    _ incoming: [BackupRSSFeed],
    local: [RSSFeed],
    priorMap: [UUID: UUID]
  ) -> [UUID: UUID] {
    let existingIDs = Set(local.map(\.id))
    let localByID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
    var reserved = Set(incoming.map(\.id))
    var matches: [UUID: UUID] = [:]
    let sortedIncoming = incoming.sorted { $0.id.uuidString < $1.id.uuidString }
    for feed in sortedIncoming where !existingIDs.contains(feed.id) {
      guard let targetID = priorMap[feed.id],
        !reserved.contains(targetID),
        localByID[targetID] != nil
      else { continue }
      matches[feed.id] = targetID
      reserved.insert(targetID)
    }
    return matches
  }

  // Surface cross-ID redacted-metadata matches without a prior restore mapping as ambiguous.
  // Do not reserve matched local feeds so multiple incoming feeds sharing redacted metadata all
  // require an explicit user choice.
  private static func ambiguousRSSFeedMatches(
    _ incoming: [BackupRSSFeed],
    local: [RSSFeed],
    priorMatches: [UUID: UUID]
  ) -> [UUID: UUID] {
    let existingIDs = Set(local.map(\.id))
    let reserved = Set(incoming.map(\.id)).union(priorMatches.values)
    let sortedLocal = local.sorted { $0.id.uuidString < $1.id.uuidString }
    var ambiguous: [UUID: UUID] = [:]
    for feed in incoming where !existingIDs.contains(feed.id) && priorMatches[feed.id] == nil {
      if let match = sortedLocal.first(where: {
        !reserved.contains($0.id) && rssFeedsEffectivelyMatch(feed, $0)
      }) {
        ambiguous[feed.id] = match.id
      }
    }
    return ambiguous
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
