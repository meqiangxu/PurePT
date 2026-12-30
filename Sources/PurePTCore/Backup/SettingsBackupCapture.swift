import CryptoKit
import Foundation

/// Read-only snapshot of live macOS settings used for capture, diffing, and stale-preview checks.
public struct LiveSettingsSnapshot: Equatable, Sendable {
  /// Persisted server profiles (passwords scrubbed).
  public var serverProfiles: [ServerProfile]
  /// Persisted selected server profile UUID, if set.
  public var selectedProfileID: UUID?
  /// PT Safe Mode enabled flag (fail-closed default `true`).
  public var ptSafeModeEnabled: Bool
  /// Hit & Run policy.
  public var hitAndRunPolicy: HitAndRunPolicy
  /// Tracker quota alert policy.
  public var trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy
  /// Disk reclaim criteria.
  public var reclaimCriteria: ReclaimCriteria
  /// Confirm before deleting torrents toggle.
  public var confirmBeforeDelete: Bool
  /// Persisted RSS feeds (includes `seenItemKeys` for preservation during restore).
  public var rssFeeds: [RSSFeed]
  /// Previously recorded incoming-to-local RSS feed UUID mappings from prior restores.
  public var restoredRSSFeedIDMap: [UUID: UUID]
  /// Persisted watch folder settings.
  public var watchFolder: BackupWatchFolderSettings
  /// Local macOS notification settings.
  public var notifications: NotificationSettings
  /// External push notification settings (metadata only).
  public var pushNotifications: PushNotificationSettings
  /// Explicit allowlisted general preferences.
  public var generalPreferences: BackupGeneralPreferences
  /// Optional forward-compatible site defaults entries.
  public var siteDefaults: [BackupSiteDefaultEntry]?
  /// SHA-256 digest of raw unreadable tracker profiles data during recovery capture.
  public var unreadableTrackerProfilesDigest: String?
  /// Profile IDs with stored credentials (or `nil` if Keychain check was denied).
  public var profileIDsWithCredentials: Set<UUID>
  /// RSS feed IDs with stored URLs (or `nil` if Keychain check was denied).
  public var rssFeedIDsWithURLs: Set<UUID>
  /// Push channel IDs with stored secrets.
  public var pushChannelIDsWithSecrets: Set<UUID>
  /// Whether any Keychain read was denied during capture.
  public var hadDeniedKeychainAccess: Bool
  /// Section IDs explicitly persisted in local storage, or `nil` when constructed directly.
  public var persistedSectionIDs: Set<String>?
  /// Deterministic SHA-256 fingerprint of this live settings state.
  public var stateFingerprint: String

  /// Whether live tracker profiles could not be decoded during a recovery capture.
  public var hasUnreadableTrackerProfiles: Bool {
    unreadableTrackerProfilesDigest != nil
  }

  /// Creates a live settings snapshot and computes its fingerprint when omitted.
  public init(
    serverProfiles: [ServerProfile],
    selectedProfileID: UUID?,
    ptSafeModeEnabled: Bool,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy,
    reclaimCriteria: ReclaimCriteria,
    confirmBeforeDelete: Bool,
    rssFeeds: [RSSFeed],
    restoredRSSFeedIDMap: [UUID: UUID] = [:],
    watchFolder: BackupWatchFolderSettings,
    notifications: NotificationSettings,
    pushNotifications: PushNotificationSettings,
    generalPreferences: BackupGeneralPreferences,
    siteDefaults: [BackupSiteDefaultEntry]? = nil,
    unreadableTrackerProfilesDigest: String? = nil,
    profileIDsWithCredentials: Set<UUID> = [],
    rssFeedIDsWithURLs: Set<UUID> = [],
    pushChannelIDsWithSecrets: Set<UUID> = [],
    hadDeniedKeychainAccess: Bool = false,
    persistedSectionIDs: Set<String>? = nil,
    stateFingerprint: String? = nil
  ) {
    self.serverProfiles = serverProfiles
    self.selectedProfileID = selectedProfileID
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.hitAndRunPolicy = hitAndRunPolicy
    self.trackerQuotaAlertPolicy = trackerQuotaAlertPolicy
    self.reclaimCriteria = reclaimCriteria
    self.confirmBeforeDelete = confirmBeforeDelete
    self.rssFeeds = rssFeeds
    self.restoredRSSFeedIDMap = restoredRSSFeedIDMap
    self.watchFolder = watchFolder
    self.notifications = notifications
    self.pushNotifications = pushNotifications
    self.generalPreferences = generalPreferences
    self.siteDefaults = siteDefaults
    self.unreadableTrackerProfilesDigest = unreadableTrackerProfilesDigest
    self.profileIDsWithCredentials = profileIDsWithCredentials
    self.rssFeedIDsWithURLs = rssFeedIDsWithURLs
    self.pushChannelIDsWithSecrets = pushChannelIDsWithSecrets
    self.hadDeniedKeychainAccess = hadDeniedKeychainAccess
    self.persistedSectionIDs = persistedSectionIDs
    self.stateFingerprint =
      stateFingerprint
      ?? SettingsBackupCaptureService.computeStateFingerprint(
        serverProfiles: serverProfiles,
        selectedProfileID: selectedProfileID,
        ptSafeModeEnabled: ptSafeModeEnabled,
        hitAndRunPolicy: hitAndRunPolicy,
        trackerQuotaAlertPolicy: trackerQuotaAlertPolicy,
        reclaimCriteria: reclaimCriteria,
        confirmBeforeDelete: confirmBeforeDelete,
        rssFeeds: rssFeeds,
        restoredRSSFeedIDMap: restoredRSSFeedIDMap,
        watchFolder: watchFolder,
        notifications: notifications,
        pushNotifications: pushNotifications,
        generalPreferences: generalPreferences,
        siteDefaults: siteDefaults,
        persistedSectionIDs: persistedSectionIDs,
        unreadableTrackerProfilesDigest: unreadableTrackerProfilesDigest
      )
  }
}

/// Non-mutating, strict reader capturing live settings into a backup payload or diff snapshot.
public enum SettingsBackupCaptureService: Sendable {
  /// Captures a read-only snapshot and allowlisted backup payload without mutating stores.
  public static func captureLiveSnapshot(
    profileStore: PurePTStore,
    rssFeedStore: RSSFeedStore,
    userDefaults: UserDefaults,
    pushSecretStore: (any PushSecretStoring)?,
    appVersion: String,
    capturedAt: Date = Date(),
    allowUnreadableTrackerProfiles: Bool = false
  ) throws -> (snapshot: LiveSettingsSnapshot, payload: SettingsBackupPayload) {
    PurePTStore.persistenceLock.lock()
    defer { PurePTStore.persistenceLock.unlock() }
    try rssFeedStore.flush()
    let profilesInspection = try profileStore.inspectPersistedProfilesReadOnly()
    let profiles: [ServerProfile]
    switch profilesInspection {
    case .empty:
      profiles = []
    case .loaded(let loaded, _):
      profiles = loaded
    }

    let selectedProfileID = profileStore.selectedProfileID()
    let hasPersistedPTSafeMode = profileStore.hasPersistedPTSafeMode()
    let ptSafeModeEnabled = profileStore.isPTSafeModeEnabled()
    let rawHitAndRunPolicy = try profileStore.inspectHitAndRunPolicyReadOnly()
    let hitAndRunPolicy = rawHitAndRunPolicy ?? HitAndRunPolicy()
    let siteDefaults: [BackupSiteDefaultEntry]?
    let unreadableTrackerProfilesDigest: String?
    do {
      siteDefaults = try profileStore.loadTrackerProfilesStrict()?.map {
        try BackupSiteDefaultEntry(tracker: $0)
      }
      unreadableTrackerProfilesDigest = nil
    } catch PurePTStoreError.decodingFailed {
      guard allowUnreadableTrackerProfiles else {
        throw PurePTStoreError.decodingFailed(
          L10n.string("Saved tracker profiles could not be read.")
        )
      }
      siteDefaults = nil
      unreadableTrackerProfilesDigest = Self.digestRawTrackerProfiles(
        profileStore.rawTrackerProfilesObject()
      )
    }
    let rawTrackerQuotaAlertPolicy = try decodeOptionalJSON(
      TrackerQuotaAlertPolicy.self,
      key: AppPersistenceKeys.trackerQuotaAlertPolicy,
      userDefaults: userDefaults,
      label: "tracker quota alert policy"
    )
    let trackerQuotaAlertPolicy = rawTrackerQuotaAlertPolicy ?? TrackerQuotaAlertPolicy()
    let rawReclaimCriteria = try decodeOptionalJSON(
      ReclaimCriteria.self,
      key: AppPersistenceKeys.reclaimCriteria,
      userDefaults: userDefaults,
      label: "reclaim criteria"
    )
    let reclaimCriteria = rawReclaimCriteria ?? ReclaimCriteria()
    let hasPersistedConfirmBeforeDelete =
      userDefaults.object(forKey: AppPersistenceKeys.confirmBeforeDelete) != nil
    let confirmBeforeDelete =
      userDefaults.object(forKey: AppPersistenceKeys.confirmBeforeDelete) as? Bool ?? true

    let rssInspection = rssFeedStore.inspectPersistedFeedsReadOnly()
    let rssFeeds: [RSSFeed]
    switch rssInspection {
    case .empty:
      rssFeeds = []
    case .loaded(let loaded):
      rssFeeds = loaded
    case .partial(_, let failedCount):
      throw SettingsBackupError.incompleteOrCorruptSource(
        L10n.format("%lld RSS feed entry(ies) could not be read.", Int64(failedCount))
      )
    case .corrupt(let detail):
      throw SettingsBackupError.incompleteOrCorruptSource(
        L10n.format("RSS feed store is unreadable: %@", detail)
      )
    }
    let restoredRSSFeedIDMap = try decodeRestoredRSSFeedIDMap(userDefaults: userDefaults)

    let rawWatchFolder = try decodeOptionalJSON(
      BackupWatchFolderSettings.self,
      key: AppPersistenceKeys.watchFolderSettings,
      userDefaults: userDefaults,
      label: "watch folder settings"
    )
    let watchFolder = rawWatchFolder ?? BackupWatchFolderSettings()
    let rawNotifications = try decodeOptionalJSON(
      NotificationSettings.self,
      key: AppPersistenceKeys.notificationSettings,
      userDefaults: userDefaults,
      label: "notification settings"
    )
    let notifications = rawNotifications ?? NotificationSettings()
    let rawPushNotifications = try decodeOptionalJSON(
      PushNotificationSettings.self,
      key: AppPersistenceKeys.pushNotificationSettings,
      userDefaults: userDefaults,
      label: "push notification settings"
    )
    let pushNotifications = rawPushNotifications ?? PushNotificationSettings()

    let hasPersistedGeneralPreferences = Self.generalPreferenceKeys.contains {
      userDefaults.object(forKey: $0) != nil
    }
    var persistedSectionIDs = Set<String>()
    if hasPersistedPTSafeMode { persistedSectionIDs.insert("policy:ptSafeMode") }
    if hasPersistedConfirmBeforeDelete {
      persistedSectionIDs.insert("policy:confirmBeforeDelete")
    }
    if rawHitAndRunPolicy != nil || siteDefaults != nil {
      persistedSectionIDs.insert("policy:hitAndRun")
    }
    if rawTrackerQuotaAlertPolicy != nil { persistedSectionIDs.insert("policy:trackerQuota") }
    if rawReclaimCriteria != nil { persistedSectionIDs.insert("policy:reclaimCriteria") }
    if rawWatchFolder != nil { persistedSectionIDs.insert("watchFolder") }
    if rawNotifications != nil { persistedSectionIDs.insert("notifications") }
    if rawPushNotifications != nil { persistedSectionIDs.insert("pushNotifications") }
    if hasPersistedGeneralPreferences { persistedSectionIDs.insert("generalPreferences") }

    let generalPreferences = BackupGeneralPreferences(
      languageMode: userDefaults.string(forKey: AppPersistenceKeys.languageMode)
        ?? AppLanguageMode.system.rawValue,
      appearanceMode: userDefaults.string(forKey: AppPersistenceKeys.appearanceMode) ?? "system",
      pollingInterval: userDefaults.object(forKey: AppPersistenceKeys.pollingInterval) as? Double
        ?? PollingBackoffPolicy.defaultPollingInterval,
      fleetPollingInterval: userDefaults.object(forKey: AppPersistenceKeys.fleetPollingInterval)
        as? Double ?? FleetMonitor.defaultPollingInterval,
      pausePollingInBackground: userDefaults.object(
        forKey: AppPersistenceKeys.pausePollingInBackground
      ) as? Bool ?? false,
      menuBarDisplayMode: userDefaults.string(forKey: AppPersistenceKeys.menuBarDisplayMode)
        ?? "compactStacked",
      isSidebarSparklineExpanded: userDefaults.object(
        forKey: AppPersistenceKeys.isSidebarSparklineExpanded
      ) as? Bool ?? true,
      isSidebarTrackersExpanded: userDefaults.object(
        forKey: AppPersistenceKeys.isSidebarTrackersExpanded
      ) as? Bool ?? true,
      isSidebarLabelsExpanded: userDefaults.object(
        forKey: AppPersistenceKeys.isSidebarLabelsExpanded
      ) as? Bool ?? true,
      torrentViewMode: userDefaults.string(forKey: AppPersistenceKeys.torrentViewMode) ?? "cards",
      cardDensity: userDefaults.string(forKey: AppPersistenceKeys.cardDensity) ?? "comfortable",
      dockBadgeMode: userDefaults.string(forKey: AppPersistenceKeys.dockBadgeMode)
        ?? "countAndProgress",
      autoCheckForUpdates: userDefaults.object(forKey: AppPersistenceKeys.autoCheckForUpdates)
        as? Bool ?? true,
      updateCheckFrequency: userDefaults.string(forKey: AppPersistenceKeys.updateCheckFrequency)
        ?? UpdateCheckFrequency.daily.rawValue
    )

    var hadDeniedKeychain = false
    var profileIDsWithCredentials = Set<UUID>()
    var credentialReentryItems: [CredentialReentryItem] = []
    var seenCredentialIDs = Set<String>()
    func appendCredentialReentry(
      kind: CredentialReentryItem.Kind,
      targetID: UUID,
      displayName: String
    ) {
      let item = CredentialReentryItem(
        kind: kind,
        targetID: targetID,
        displayName: displayName
      )
      if seenCredentialIDs.insert(item.id).inserted {
        credentialReentryItems.append(item)
      }
    }

    for profile in profiles {
      do {
        if try profileStore.hasStoredCredential(for: profile.id) {
          profileIDsWithCredentials.insert(profile.id)
          appendCredentialReentry(
            kind: .serverPassword,
            targetID: profile.id,
            displayName: profile.name
          )
        }
      } catch {
        hadDeniedKeychain = true
        appendCredentialReentry(
          kind: .serverPassword,
          targetID: profile.id,
          displayName: profile.name
        )
      }
    }

    var rssFeedIDsWithURLs = Set<UUID>()
    for feed in rssFeeds {
      do {
        if let rawURL = try rssFeedStore.loadFeedURL(for: feed.id), !rawURL.isEmpty {
          rssFeedIDsWithURLs.insert(feed.id)
        }
      } catch {
        hadDeniedKeychain = true
      }
      appendCredentialReentry(
        kind: .rssFeedURL,
        targetID: feed.id,
        displayName: feed.name
      )
    }

    var pushChannelIDsWithSecrets = Set<UUID>()
    if let pushSecretStore {
      for channel in pushNotifications.channels {
        do {
          if let secret = try pushSecretStore.loadSecret(forKey: channel.id.uuidString),
            !secret.isEmpty
          {
            pushChannelIDsWithSecrets.insert(channel.id)
            appendCredentialReentry(
              kind: .pushChannelSecret,
              targetID: channel.id,
              displayName: channel.name
            )
          }
        } catch {
          hadDeniedKeychain = true
          appendCredentialReentry(
            kind: .pushChannelSecret,
            targetID: channel.id,
            displayName: channel.name
          )
        }
      }
    }

    let backupProfiles = profiles.map { profile in
      BackupServerProfile(
        from: profile,
        hadStoredCredential: profileIDsWithCredentials.contains(profile.id)
      )
    }
    var backupWatch = watchFolder
    if let destinations = watchFolder.discoveredDestinations {
      var portable: [UUID: BackupDiscoveredDestination] = [:]
      for (id, destination) in destinations {
        guard let original = profiles.first(where: { $0.id == id }),
          original.engine == destination.engine,
          original.normalizedEndpointKey == destination.endpoint,
          let sanitized = backupProfiles.first(where: { $0.id == id })
        else { continue }
        portable[id] = BackupDiscoveredDestination(
          engine: destination.engine, endpoint: sanitized.normalizedEndpointKey,
          path: destination.path)
      }
      backupWatch.discoveredDestinations = portable
    }
    for profile in profiles where profile.rpcPath.contains("?") {
      appendCredentialReentry(
        kind: .serverPassword,
        targetID: profile.id,
        displayName: profile.name
      )
    }
    let backupFeeds = rssFeeds.map { feed in
      BackupRSSFeed(
        from: feed,
        hadStoredFeedURL: rssFeedIDsWithURLs.contains(feed.id)
      )
    }
    let backupPush = BackupPushNotificationSettings(
      isEnabled: pushNotifications.isEnabled,
      channels: pushNotifications.channels,
      triggers: pushNotifications.triggers,
      cooldownMinutes: pushNotifications.cooldownMinutes,
      channelIDsRequiringSecrets: Array(pushChannelIDsWithSecrets).sorted {
        $0.uuidString < $1.uuidString
      }
    )

    let snapshot = LiveSettingsSnapshot(
      serverProfiles: profiles,
      selectedProfileID: selectedProfileID,
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerQuotaAlertPolicy: trackerQuotaAlertPolicy,
      reclaimCriteria: reclaimCriteria,
      confirmBeforeDelete: confirmBeforeDelete,
      rssFeeds: rssFeeds,
      restoredRSSFeedIDMap: restoredRSSFeedIDMap,
      watchFolder: watchFolder,
      notifications: notifications,
      pushNotifications: pushNotifications,
      generalPreferences: generalPreferences,
      siteDefaults: siteDefaults,
      unreadableTrackerProfilesDigest: unreadableTrackerProfilesDigest,
      profileIDsWithCredentials: profileIDsWithCredentials,
      rssFeedIDsWithURLs: rssFeedIDsWithURLs,
      pushChannelIDsWithSecrets: pushChannelIDsWithSecrets,
      hadDeniedKeychainAccess: hadDeniedKeychain,
      persistedSectionIDs: persistedSectionIDs
    )

    let payload = SettingsBackupPayload(
      capturedAt: capturedAt,
      appVersion: appVersion,
      serverProfiles: backupProfiles,
      selectedProfileID: selectedProfileID,
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerQuotaAlertPolicy: trackerQuotaAlertPolicy,
      reclaimCriteria: reclaimCriteria,
      confirmBeforeDelete: confirmBeforeDelete,
      rssFeeds: backupFeeds,
      watchFolder: backupWatch,
      notifications: notifications,
      pushNotifications: backupPush,
      generalPreferences: generalPreferences,
      siteDefaults: siteDefaults,
      exclusions: .standard,
      credentialsRequiringReentry: credentialReentryItems
    )

    return (snapshot, payload)
  }

  /// Computes a canonical SHA-256 fingerprint for stale-preview detection.
  public static func computeLocalStateFingerprint(from snapshot: LiveSettingsSnapshot) -> String {
    computeStateFingerprint(
      serverProfiles: snapshot.serverProfiles,
      selectedProfileID: snapshot.selectedProfileID,
      ptSafeModeEnabled: snapshot.ptSafeModeEnabled,
      hitAndRunPolicy: snapshot.hitAndRunPolicy,
      trackerQuotaAlertPolicy: snapshot.trackerQuotaAlertPolicy,
      reclaimCriteria: snapshot.reclaimCriteria,
      confirmBeforeDelete: snapshot.confirmBeforeDelete,
      rssFeeds: snapshot.rssFeeds,
      restoredRSSFeedIDMap: snapshot.restoredRSSFeedIDMap,
      watchFolder: snapshot.watchFolder,
      notifications: snapshot.notifications,
      pushNotifications: snapshot.pushNotifications,
      generalPreferences: snapshot.generalPreferences,
      siteDefaults: snapshot.siteDefaults,
      persistedSectionIDs: snapshot.persistedSectionIDs,
      unreadableTrackerProfilesDigest: snapshot.unreadableTrackerProfilesDigest
    )
  }

  private static let generalPreferenceKeys: [String] = [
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
  ]

  static func computeStateFingerprint(
    serverProfiles: [ServerProfile],
    selectedProfileID: UUID?,
    ptSafeModeEnabled: Bool,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy,
    reclaimCriteria: ReclaimCriteria,
    confirmBeforeDelete: Bool,
    rssFeeds: [RSSFeed],
    restoredRSSFeedIDMap: [UUID: UUID] = [:],
    watchFolder: BackupWatchFolderSettings,
    notifications: NotificationSettings,
    pushNotifications: PushNotificationSettings,
    generalPreferences: BackupGeneralPreferences,
    siteDefaults: [BackupSiteDefaultEntry]?,
    persistedSectionIDs: Set<String>? = nil,
    unreadableTrackerProfilesDigest: String? = nil
  ) -> String {
    struct FingerprintBody: Codable {
      let serverProfiles: [ServerProfile]
      let selectedProfileID: UUID?
      let ptSafeModeEnabled: Bool
      let hitAndRunPolicy: HitAndRunPolicy
      let trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy
      let reclaimCriteria: ReclaimCriteria
      let confirmBeforeDelete: Bool
      let rssFeeds: [RSSFeed]
      let restoredRSSFeedIDMap: [String: String]
      let watchFolder: BackupWatchFolderSettings
      let destinations: [String: BackupDiscoveredDestination]?
      let notifications: NotificationSettings
      let pushNotifications: PushNotificationSettings
      let generalPreferences: BackupGeneralPreferences
      let siteDefaults: [BackupSiteDefaultEntry]?
      let persistedSectionIDs: [String]?
      let unreadableTrackerProfilesDigest: String?
    }
    var canonicalWatch = watchFolder
    canonicalWatch.discoveredDestinations = nil
    let canonicalRSSRemap = restoredRSSFeedIDMap.reduce(into: [String: String]()) {
      $0[$1.key.uuidString] = $1.value.uuidString
    }
    let body = FingerprintBody(
      serverProfiles: serverProfiles,
      selectedProfileID: selectedProfileID,
      ptSafeModeEnabled: ptSafeModeEnabled,
      hitAndRunPolicy: hitAndRunPolicy,
      trackerQuotaAlertPolicy: trackerQuotaAlertPolicy,
      reclaimCriteria: reclaimCriteria,
      confirmBeforeDelete: confirmBeforeDelete,
      rssFeeds: rssFeeds,
      restoredRSSFeedIDMap: canonicalRSSRemap,
      watchFolder: canonicalWatch,
      destinations: watchFolder.discoveredDestinations?.reduce(into: [:]) {
        $0[$1.key.uuidString] = $1.value
      },
      notifications: notifications,
      pushNotifications: pushNotifications,
      generalPreferences: generalPreferences,
      siteDefaults: siteDefaults,
      persistedSectionIDs: persistedSectionIDs.map { $0.sorted() },
      unreadableTrackerProfilesDigest: unreadableTrackerProfilesDigest
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = (try? encoder.encode(body)) ?? Data()
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func digestRawTrackerProfiles(_ raw: Any?) -> String {
    guard let raw else { return "absent" }
    let tag: String
    let payload: Data
    if let data = raw as? Data {
      tag = "data"
      payload = data
    } else if let str = raw as? String {
      tag = "string"
      payload = Data(str.utf8)
    } else if let number = raw as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        tag = "bool"
        payload = Data([number.boolValue ? 1 : 0])
      } else if let plistData = try? PropertyListSerialization.data(
        fromPropertyList: number,
        format: .xml,
        options: 0
      ) {
        tag = "number"
        payload = plistData
      } else {
        tag = "number"
        payload = Data(number.stringValue.utf8)
      }
    } else if let date = raw as? Date {
      tag = "date"
      payload = Data("\(date.timeIntervalSince1970)".utf8)
    } else if let plistData = try? PropertyListSerialization.data(
      fromPropertyList: canonicalizePlistValue(raw),
      format: .xml,
      options: 0
    ) {
      let kind =
        raw is [String: Any]
        ? "dict"
        : raw is [Any]
          ? "array"
          : "plist"
      tag = kind
      payload = plistData
    } else {
      tag = "other"
      payload = Data(String(describing: raw).utf8)
    }
    var hasher = SHA256()
    hasher.update(data: Data(tag.utf8))
    hasher.update(data: Data([0]))
    hasher.update(data: payload)
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func canonicalizePlistValue(_ value: Any) -> Any {
    if let dict = value as? [String: Any] {
      return dict.keys.sorted().map { key -> [String: Any] in
        ["k": key, "v": canonicalizePlistValue(dict[key] as Any)]
      }
    }
    if let array = value as? [Any] {
      return array.map { canonicalizePlistValue($0) }
    }
    return value
  }

  private static func decodeRestoredRSSFeedIDMap(
    userDefaults: UserDefaults
  ) throws -> [UUID: UUID] {
    guard
      let rawMap = try decodeOptionalJSON(
        [String: String].self,
        key: AppPersistenceKeys.restoredRSSFeedIDMap,
        userDefaults: userDefaults,
        label: "RSS restore mapping"
      )
    else {
      return [:]
    }
    var decoded: [UUID: UUID] = [:]
    for (sourceRaw, targetRaw) in rawMap {
      guard let sourceID = UUID(uuidString: sourceRaw),
        let targetID = UUID(uuidString: targetRaw),
        decoded[sourceID] == nil
      else {
        throw SettingsBackupError.incompleteOrCorruptSource(
          L10n.format("Could not read saved %@.", "RSS restore mapping")
        )
      }
      decoded[sourceID] = targetID
    }
    return decoded
  }

  private static func decodeOptionalJSON<T: Decodable>(
    _ type: T.Type,
    key: String,
    userDefaults: UserDefaults,
    label: String
  ) throws -> T? {
    guard let raw = userDefaults.object(forKey: key) else { return nil }
    guard let data = raw as? Data else {
      throw SettingsBackupError.incompleteOrCorruptSource(
        L10n.format("Could not read saved %@.", label))
    }
    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw SettingsBackupError.incompleteOrCorruptSource(
        L10n.format("Could not read saved %@.", label)
      )
    }
  }
}
