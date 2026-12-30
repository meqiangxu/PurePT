import CryptoKit
import Foundation

/// Explicit allowlisted server profile metadata stored in a settings backup (no passwords).
public struct BackupServerProfile: Codable, Identifiable, Equatable, Sendable {
  /// Stable server profile identifier.
  public var id: UUID
  /// User-facing display name.
  public var name: String
  /// Daemon hostname or IP address.
  public var host: String
  /// Daemon TCP port.
  public var port: Int
  /// Daemon RPC or WebUI API path.
  public var rpcPath: String
  /// Whether `rpcPath` is percent-encoded.
  public var rpcPathIsPercentEncoded: Bool
  /// Whether HTTPS is used for daemon communication.
  public var useHTTPS: Bool
  /// Optional HTTP Basic Auth username (password is never backed up).
  public var username: String
  /// Saved download directory presets.
  public var downloadDirPresets: [String]
  /// Remote-to-local mount path mappings.
  public var remotePathMappings: [RemotePathMapping]
  /// Opt-in background fleet monitoring flag.
  public var fleetMonitoringEnabled: Bool
  /// Backend engine type.
  public var engine: EngineKind
  /// Whether a password/credential existed at capture time (requiring re-entry on restore).
  public var hadStoredCredential: Bool
  /// Ordered alternative endpoints (including disabled entries), or `nil` in v2.5 archives.
  public var alternativeEndpoints: [ServerEndpoint]?

  /// Creates a secret-free backup representation of a `ServerProfile`.
  public init(
    id: UUID,
    name: String,
    host: String,
    port: Int,
    rpcPath: String,
    rpcPathIsPercentEncoded: Bool = false,
    useHTTPS: Bool,
    username: String,
    downloadDirPresets: [String],
    remotePathMappings: [RemotePathMapping],
    fleetMonitoringEnabled: Bool,
    engine: EngineKind,
    hadStoredCredential: Bool,
    alternativeEndpoints: [ServerEndpoint]? = nil
  ) {
    self.id = id
    self.name = name
    self.host = host
    self.port = port
    self.rpcPath = rpcPath
    self.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    self.useHTTPS = useHTTPS
    self.username = username
    self.downloadDirPresets = downloadDirPresets
    self.remotePathMappings = remotePathMappings
    self.fleetMonitoringEnabled = fleetMonitoringEnabled
    self.engine = engine
    self.hadStoredCredential = hadStoredCredential
    self.alternativeEndpoints = alternativeEndpoints
  }

  /// Creates a backup profile from a live `ServerProfile` while scrubbing any password.
  public init(from profile: ServerProfile, hadStoredCredential: Bool) {
    self.id = profile.id
    self.name = profile.name
    self.host = profile.host
    self.port = profile.port
    self.rpcPath = String(profile.rpcPath.prefix { $0 != "?" })
    self.rpcPathIsPercentEncoded = profile.rpcPathIsPercentEncoded
    self.useHTTPS = profile.useHTTPS
    self.username = profile.username
    self.downloadDirPresets = profile.downloadDirPresets
    self.remotePathMappings = profile.remotePathMappings
    self.fleetMonitoringEnabled = profile.fleetMonitoringEnabled
    self.engine = profile.engine
    var strippedAlternativeQuery = false
    if profile.alternativeEndpoints.isEmpty {
      self.alternativeEndpoints = nil
    } else {
      self.alternativeEndpoints = profile.alternativeEndpoints.map { endpoint in
        let result = endpoint.strippingRPCPathQuery()
        if result.strippedQuery {
          strippedAlternativeQuery = true
        }
        return result.endpoint.requiringReview()
      }
    }
    self.hadStoredCredential =
      hadStoredCredential || profile.rpcPath.contains("?") || strippedAlternativeQuery
  }

  /// Converts this backup entry into a `ServerProfile` with an empty password.
  public func toServerProfile(
    withID overrideID: UUID? = nil,
    requireEndpointReview: Bool = false
  ) -> ServerProfile {
    let restoredAlternatives = (alternativeEndpoints ?? []).map { endpoint in
      let scrubbed = endpoint.strippingRPCPathQuery().endpoint
      return requireEndpointReview ? scrubbed.requiringReview() : scrubbed
    }
    var profile = ServerProfile(
      id: overrideID ?? id,
      name: name,
      host: host,
      port: port,
      rpcPath: rpcPath,
      useHTTPS: useHTTPS,
      username: username,
      password: "",
      downloadDirPresets: downloadDirPresets,
      remotePathMappings: remotePathMappings,
      fleetMonitoringEnabled: fleetMonitoringEnabled,
      engine: engine,
      alternativeEndpoints: restoredAlternatives,
      activeEndpointID: nil
    )
    profile.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    return profile
  }

  /// Compares the backend and effective request path before keeping local credentials.
  func matchesRestoreEndpoint(_ local: ServerProfile) -> Bool {
    let incoming = toServerProfile()
    return incoming.matchesEndpoint(of: local)
      && incoming.rpcPathIsPercentEncoded == local.rpcPathIsPercentEncoded
      && incoming.username == local.username
  }

  /// Normalized endpoint key matching `ServerProfile.normalizedEndpointKey`.
  public var normalizedEndpointKey: String {
    toServerProfile().normalizedEndpointKey
  }
}

/// Explicit allowlisted RSS feed metadata and filter rules (no raw feed URL).
public struct BackupRSSFeed: Codable, Identifiable, Equatable, Sendable {
  /// Stable RSS feed identifier.
  public var id: UUID
  /// User-facing feed display name.
  public var name: String
  /// Passkey-redacted URL preview for display and matching.
  public var redactedURLPreview: String
  /// Poll interval in minutes.
  public var pollIntervalMinutes: Int
  /// Whether periodic polling was enabled.
  public var isEnabled: Bool
  /// Configured filter rules for this feed.
  public var rules: [RSSFilterRule]
  /// Whether a secret feed URL existed in Keychain at capture time.
  public var hadStoredFeedURL: Bool

  /// Creates a secret-free backup representation of an `RSSFeed`.
  public init(
    id: UUID,
    name: String,
    redactedURLPreview: String,
    pollIntervalMinutes: Int,
    isEnabled: Bool,
    rules: [RSSFilterRule],
    hadStoredFeedURL: Bool
  ) {
    self.id = id
    self.name = name
    self.redactedURLPreview = SensitiveTextRedactor.redactTrackerURL(redactedURLPreview)
    self.pollIntervalMinutes = RSSFeed.clampPollInterval(pollIntervalMinutes)
    self.isEnabled = isEnabled
    self.rules = rules
    self.hadStoredFeedURL = hadStoredFeedURL
  }

  /// Creates a backup feed from a live `RSSFeed`, excluding transient state and raw URLs.
  public init(from feed: RSSFeed, hadStoredFeedURL: Bool) {
    self.init(
      id: feed.id,
      name: feed.name,
      redactedURLPreview: feed.redactedURLPreview,
      pollIntervalMinutes: feed.pollIntervalMinutes,
      isEnabled: feed.isEnabled,
      rules: feed.rules,
      hadStoredFeedURL: hadStoredFeedURL
    )
  }

  /// Converts this backup feed into a live `RSSFeed` requiring baseline before auto-adds.
  public func toRSSFeed(
    withID overrideID: UUID? = nil,
    preservingSeenKeys existingSeenKeys: [String] = []
  ) -> RSSFeed {
    RSSFeed(
      id: overrideID ?? id,
      name: name,
      redactedURLPreview: SensitiveTextRedactor.redactTrackerURL(redactedURLPreview),
      pollIntervalMinutes: pollIntervalMinutes,
      isEnabled: isEnabled,
      rules: rules,
      seenItemKeys: existingSeenKeys,
      hasCompletedInitialBaseline: false,
      lastFetchedAt: nil,
      lastErrorMessage: nil
    )
  }
}

/// Discovered auto-add download destination scoped to a specific server profile UUID.
public struct BackupDiscoveredDestination: Codable, Equatable, Sendable {
  /// Backend engine kind for the destination.
  public var engine: EngineKind
  /// Normalized endpoint key for the destination.
  public var endpoint: String
  /// Daemon download directory path.
  public var path: String

  /// Creates a discovered destination record.
  public init(engine: EngineKind, endpoint: String, path: String) {
    self.engine = engine
    self.endpoint = endpoint
    self.path = path
  }
}

/// Explicit allowlisted watch folder settings matching macOS `WatchFolderSettings`.
public struct BackupWatchFolderSettings: Codable, Equatable, Sendable {
  /// Whether watch folder monitoring is enabled.
  public var isEnabled: Bool
  /// Local folder path watched for `.torrent` files.
  public var folderPath: String
  /// Raw value of the watch folder import mode.
  public var importMode: String
  /// Shared auto-add download directory path.
  public var autoAddDownloadDir: String
  /// Whether auto-added torrents start paused.
  public var autoAddPaused: Bool
  /// Whether imported `.torrent` files are moved to Trash.
  public var moveToTrashAfterImport: Bool
  /// Per-profile discovered auto-add destinations keyed by profile UUID.
  public var discoveredDestinations: [UUID: BackupDiscoveredDestination]?

  /// Creates watch folder backup settings.
  public init(
    isEnabled: Bool = false,
    folderPath: String = "",
    importMode: String = "openAddSheet",
    autoAddDownloadDir: String = "",
    autoAddPaused: Bool = false,
    moveToTrashAfterImport: Bool = false,
    discoveredDestinations: [UUID: BackupDiscoveredDestination]? = nil
  ) {
    self.isEnabled = isEnabled
    self.folderPath = folderPath
    self.importMode = importMode
    self.autoAddDownloadDir = autoAddDownloadDir
    self.autoAddPaused = autoAddPaused
    self.moveToTrashAfterImport = moveToTrashAfterImport
    self.discoveredDestinations = discoveredDestinations
  }
}

/// Explicit allowlisted push notification configuration without webhook tokens or secrets.
public struct BackupPushNotificationSettings: Codable, Equatable, Sendable {
  /// Global push notification toggle.
  public var isEnabled: Bool
  /// Configured push channels (metadata only, no tokens/headers).
  public var channels: [PushChannelConfig]
  /// Event trigger rules.
  public var triggers: PushEventTriggers
  /// Per-event cooldown window in minutes.
  public var cooldownMinutes: Int
  /// Channel IDs that had Keychain secrets at capture time and need re-entry.
  public var channelIDsRequiringSecrets: [UUID]

  /// Creates secret-free push notification backup settings.
  public init(
    isEnabled: Bool = false,
    channels: [PushChannelConfig] = [],
    triggers: PushEventTriggers = PushEventTriggers(),
    cooldownMinutes: Int = 15,
    channelIDsRequiringSecrets: [UUID] = []
  ) {
    self.isEnabled = isEnabled
    self.channels = channels
    self.triggers = triggers
    self.cooldownMinutes = min(max(cooldownMinutes, 0), 1_440)
    self.channelIDsRequiringSecrets = channelIDsRequiringSecrets
  }

  /// Creates a `PushNotificationSettings` value from this backup payload.
  public func toPushNotificationSettings() -> PushNotificationSettings {
    PushNotificationSettings(
      isEnabled: isEnabled,
      channels: channels,
      triggers: triggers,
      cooldownMinutes: cooldownMinutes
    )
  }
}

/// Explicit allowlisted general macOS UI, polling, and update preferences.
public struct BackupGeneralPreferences: Codable, Equatable, Sendable {
  /// UI language mode raw value.
  public var languageMode: String
  /// Appearance mode raw value.
  public var appearanceMode: String
  /// Foreground polling interval in seconds.
  public var pollingInterval: Double
  /// Background fleet polling interval in seconds.
  public var fleetPollingInterval: Double
  /// Whether polling pauses in background.
  public var pausePollingInBackground: Bool
  /// Menu bar display mode raw value.
  public var menuBarDisplayMode: String
  /// Whether sidebar sparkline is expanded.
  public var isSidebarSparklineExpanded: Bool
  /// Whether sidebar trackers section is expanded.
  public var isSidebarTrackersExpanded: Bool
  /// Whether sidebar labels section is expanded.
  public var isSidebarLabelsExpanded: Bool
  /// Torrent list view mode raw value.
  public var torrentViewMode: String
  /// Card density raw value.
  public var cardDensity: String
  /// Dock badge mode raw value.
  public var dockBadgeMode: String
  /// Automatic update check preference.
  public var autoCheckForUpdates: Bool
  /// Update check frequency raw value.
  public var updateCheckFrequency: String

  /// Creates allowlisted general preferences.
  public init(
    languageMode: String = AppLanguageMode.system.rawValue,
    appearanceMode: String = "system",
    pollingInterval: Double = PollingBackoffPolicy.defaultPollingInterval,
    fleetPollingInterval: Double = FleetMonitor.defaultPollingInterval,
    pausePollingInBackground: Bool = false,
    menuBarDisplayMode: String = "compactStacked",
    isSidebarSparklineExpanded: Bool = true,
    isSidebarTrackersExpanded: Bool = true,
    isSidebarLabelsExpanded: Bool = true,
    torrentViewMode: String = "cards",
    cardDensity: String = "comfortable",
    dockBadgeMode: String = "countAndProgress",
    autoCheckForUpdates: Bool = true,
    updateCheckFrequency: String = UpdateCheckFrequency.daily.rawValue
  ) {
    self.languageMode = languageMode
    self.appearanceMode = appearanceMode
    self.pollingInterval = PollingBackoffPolicy.sanitizePollingInterval(pollingInterval)
    self.fleetPollingInterval = FleetMonitor.sanitizePollingInterval(fleetPollingInterval)
    self.pausePollingInBackground = pausePollingInBackground
    self.menuBarDisplayMode = menuBarDisplayMode
    self.isSidebarSparklineExpanded = isSidebarSparklineExpanded
    self.isSidebarTrackersExpanded = isSidebarTrackersExpanded
    self.isSidebarLabelsExpanded = isSidebarLabelsExpanded
    self.torrentViewMode = torrentViewMode
    self.cardDensity = cardDensity
    self.dockBadgeMode = dockBadgeMode
    self.autoCheckForUpdates = autoCheckForUpdates
    self.updateCheckFrequency = updateCheckFrequency
  }
}

/// Versioned site defaults stored in the encrypted settings payload.
public struct BackupSiteDefaultEntry: Codable, Equatable, Sendable {
  /// Stable entry identifier.
  public var id: String
  /// Schema key describing the site default entry.
  public var key: String
  /// Opaque string representation of the entry value.
  public var value: String

  /// Creates a forward-compatible site defaults entry.
  public init(id: String, key: String, value: String) {
    self.id = id
    self.key = key
    self.value = value
  }
}

extension BackupSiteDefaultEntry {
  static let trackerKey = "trackerProfile.v1"

  init(tracker: TrackerProfile) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let value = String(decoding: try encoder.encode(tracker), as: UTF8.self)
    self.init(id: tracker.id.uuidString, key: Self.trackerKey, value: value)
  }

  static func trackers(in entries: [Self]?) throws -> [TrackerProfile]? {
    guard let entries else { return nil }
    let known = entries.filter { $0.key == trackerKey }
    guard !known.isEmpty else { return nil }
    return try known.map { entry in
      guard
        let tracker = try? JSONDecoder().decode(
          TrackerProfile.self, from: Data(entry.value.utf8)
        ), tracker.id == UUID(uuidString: entry.id)
      else {
        throw SettingsBackupError.validationFailed("Invalid tracker profile in backup.")
      }
      return tracker
    }
  }
}

/// Explicit manifest of sensitive and transient categories excluded from backups.
public struct BackupExclusionsManifest: Codable, Equatable, Sendable {
  /// Human-readable exclusion category identifiers.
  public var excludedCategories: [String]

  /// Standard exclusions applied to all P0 settings backups.
  public static let standard = BackupExclusionsManifest(
    excludedCategories: [
      "serverPasswords",
      "rssFeedURLs",
      "pushWebhookSecrets",
      "sessionCookies",
      "deviceGrants",
      "pendingApprovals",
      "transientCaches",
      "reannounceCooldowns",
      "transferHistory",
      "daemonTasks",
      "downloadedFiles",
    ]
  )

  /// Creates an exclusions manifest.
  public init(excludedCategories: [String]) {
    self.excludedCategories = excludedCategories
  }
}

/// Item whose secret was intentionally excluded and must be re-entered after restore.
public struct CredentialReentryItem: Codable, Identifiable, Equatable, Hashable, Sendable {
  /// Category of secret needing re-entry.
  public enum Kind: String, Codable, Equatable, Hashable, Sendable {
    /// Server RPC/WebUI password.
    case serverPassword
    /// Private RSS feed URL containing passkey/token.
    case rssFeedURL
    /// External push notification webhook token or secret.
    case pushChannelSecret
  }

  /// Stable identifier combining kind and target UUID.
  public var id: String { "\(kind.rawValue):\(targetID.uuidString)" }
  /// Kind of excluded secret.
  public var kind: Kind
  /// Target profile, feed, or push channel UUID (after any ID remapping).
  public var targetID: UUID
  /// Redacted display name of the target item.
  public var displayName: String

  /// Creates a credential re-entry reminder item.
  public init(kind: Kind, targetID: UUID, displayName: String) {
    self.kind = kind
    self.targetID = targetID
    self.displayName = SensitiveTextRedactor.redactSensitiveText(displayName)
  }
}

/// Summary record counts stored in backup payloads and the non-secret local index.
public struct BackupRecordCounts: Codable, Equatable, Sendable {
  /// Number of server profiles included in the backup.
  public var serverProfiles: Int
  /// Number of tracker H&R overrides included in the backup.
  public var trackerOverrides: Int
  /// Number of RSS feed subscriptions included in the backup.
  public var rssFeeds: Int
  /// Total number of RSS filter rules across all feeds.
  public var rssRules: Int
  /// Number of external push notification channels included in the backup.
  public var pushChannels: Int
  /// Number of items requiring credential re-entry after restore.
  public var credentialsRequiringReentry: Int

  /// Creates a record counts summary.
  public init(
    serverProfiles: Int,
    trackerOverrides: Int,
    rssFeeds: Int,
    rssRules: Int,
    pushChannels: Int,
    credentialsRequiringReentry: Int
  ) {
    self.serverProfiles = serverProfiles
    self.trackerOverrides = trackerOverrides
    self.rssFeeds = rssFeeds
    self.rssRules = rssRules
    self.pushChannels = pushChannels
    self.credentialsRequiringReentry = credentialsRequiringReentry
  }
}

/// Explicit allowlisted root payload encrypted inside a settings backup archive.
public struct SettingsBackupPayload: Codable, Equatable, Sendable {
  /// Current payload schema version.
  public static let currentSchemaVersion = 1

  /// Payload schema version.
  public var schemaVersion: Int
  /// Timestamp when this backup snapshot was captured.
  public var capturedAt: Date
  /// Application version that created the backup.
  public var appVersion: String
  /// Allowlisted server profiles (no passwords).
  public var serverProfiles: [BackupServerProfile]
  /// Selected active server profile UUID, if any.
  public var selectedProfileID: UUID?
  /// PT Safe Mode fail-closed toggle.
  public var ptSafeModeEnabled: Bool
  /// Hit & Run protection policy and per-tracker overrides.
  public var hitAndRunPolicy: HitAndRunPolicy
  /// Tracker quota alert policy.
  public var trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy
  /// Disk reclaimer criteria.
  public var reclaimCriteria: ReclaimCriteria
  /// Confirmation toggle before deleting torrents.
  public var confirmBeforeDelete: Bool
  /// Allowlisted RSS feed subscriptions and rules (no raw feed URLs).
  public var rssFeeds: [BackupRSSFeed]
  /// Allowlisted watch folder settings.
  public var watchFolder: BackupWatchFolderSettings
  /// Local macOS notification settings.
  public var notifications: NotificationSettings
  /// Secret-free external push notification settings.
  public var pushNotifications: BackupPushNotificationSettings
  /// Explicit general UI, polling, and update preferences.
  public var generalPreferences: BackupGeneralPreferences
  /// Optional forward-compatible site defaults entries (#329).
  public var siteDefaults: [BackupSiteDefaultEntry]?
  /// Manifest of excluded sensitive and transient categories.
  public var exclusions: BackupExclusionsManifest
  /// Items requiring secret re-entry after restore.
  public var credentialsRequiringReentry: [CredentialReentryItem]
  /// Canonical SHA-256 fingerprint of the backup settings content.
  public var contentFingerprint: String

  /// Creates a settings backup payload and computes `contentFingerprint` when omitted.
  public init(
    schemaVersion: Int = currentSchemaVersion,
    capturedAt: Date,
    appVersion: String,
    serverProfiles: [BackupServerProfile],
    selectedProfileID: UUID?,
    ptSafeModeEnabled: Bool,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy,
    reclaimCriteria: ReclaimCriteria,
    confirmBeforeDelete: Bool,
    rssFeeds: [BackupRSSFeed],
    watchFolder: BackupWatchFolderSettings,
    notifications: NotificationSettings,
    pushNotifications: BackupPushNotificationSettings,
    generalPreferences: BackupGeneralPreferences,
    siteDefaults: [BackupSiteDefaultEntry]? = nil,
    exclusions: BackupExclusionsManifest = .standard,
    credentialsRequiringReentry: [CredentialReentryItem],
    contentFingerprint: String? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.capturedAt = capturedAt
    self.appVersion = appVersion
    self.serverProfiles = serverProfiles
    self.selectedProfileID = selectedProfileID
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.hitAndRunPolicy = hitAndRunPolicy
    self.trackerQuotaAlertPolicy = trackerQuotaAlertPolicy
    self.reclaimCriteria = reclaimCriteria
    self.confirmBeforeDelete = confirmBeforeDelete
    self.rssFeeds = rssFeeds
    self.watchFolder = watchFolder
    self.notifications = notifications
    self.pushNotifications = pushNotifications
    self.generalPreferences = generalPreferences
    self.siteDefaults = siteDefaults
    self.exclusions = exclusions
    self.credentialsRequiringReentry = credentialsRequiringReentry
    if let contentFingerprint, !contentFingerprint.isEmpty {
      self.contentFingerprint = contentFingerprint
    } else {
      self.contentFingerprint = Self.computeFingerprint(
        serverProfiles: serverProfiles,
        selectedProfileID: selectedProfileID,
        ptSafeModeEnabled: ptSafeModeEnabled,
        hitAndRunPolicy: hitAndRunPolicy,
        trackerQuotaAlertPolicy: trackerQuotaAlertPolicy,
        reclaimCriteria: reclaimCriteria,
        confirmBeforeDelete: confirmBeforeDelete,
        rssFeeds: rssFeeds,
        watchFolder: watchFolder,
        notifications: notifications,
        pushNotifications: pushNotifications,
        generalPreferences: generalPreferences,
        siteDefaults: siteDefaults
      )
    }
  }

  /// Computed record counts for UI summaries and archive validation.
  public var recordCounts: BackupRecordCounts {
    BackupRecordCounts(
      serverProfiles: serverProfiles.count,
      trackerOverrides: hitAndRunPolicy.trackerOverrides.count,
      rssFeeds: rssFeeds.count,
      rssRules: rssFeeds.reduce(0) { $0 + $1.rules.count },
      pushChannels: pushNotifications.channels.count,
      credentialsRequiringReentry: credentialsRequiringReentry.count
    )
  }

  /// Computes a canonical SHA-256 hex digest over the payload's settings fields.
  public static func computeFingerprint(
    serverProfiles: [BackupServerProfile],
    selectedProfileID: UUID?,
    ptSafeModeEnabled: Bool,
    hitAndRunPolicy: HitAndRunPolicy,
    trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy,
    reclaimCriteria: ReclaimCriteria,
    confirmBeforeDelete: Bool,
    rssFeeds: [BackupRSSFeed],
    watchFolder: BackupWatchFolderSettings,
    notifications: NotificationSettings,
    pushNotifications: BackupPushNotificationSettings,
    generalPreferences: BackupGeneralPreferences,
    siteDefaults: [BackupSiteDefaultEntry]?
  ) -> String {
    struct FingerprintBody: Codable {
      let serverProfiles: [BackupServerProfile]
      let selectedProfileID: UUID?
      let ptSafeModeEnabled: Bool
      let hitAndRunPolicy: HitAndRunPolicy
      let trackerQuotaAlertPolicy: TrackerQuotaAlertPolicy
      let reclaimCriteria: ReclaimCriteria
      let confirmBeforeDelete: Bool
      let rssFeeds: [BackupRSSFeed]
      let watchFolder: BackupWatchFolderSettings
      let notifications: NotificationSettings
      let pushNotifications: BackupPushNotificationSettings
      let generalPreferences: BackupGeneralPreferences
      let siteDefaults: [BackupSiteDefaultEntry]?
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
      watchFolder: watchFolder,
      notifications: notifications,
      pushNotifications: pushNotifications,
      generalPreferences: generalPreferences,
      siteDefaults: siteDefaults
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = (try? encoder.encode(body)) ?? Data()
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

/// Non-secret metadata index describing the active verified local backup generation.
public struct BackupMetadataRecord: Codable, Equatable, Sendable {
  /// Opaque archive filename inside the local backups directory.
  public var activeFilename: String
  /// Timestamp when the active backup generation was captured.
  public var capturedAt: Date
  /// Timestamp of the last completed offline verification, if any.
  public var lastVerifiedAt: Date?
  /// Whether the most recent verification succeeded.
  public var lastVerificationSucceeded: Bool
  /// Summary counts of records contained in the archive.
  public var recordCounts: BackupRecordCounts
  /// Scope identifier describing what this archive contains.
  public var scope: String
  /// Excluded sensitive and transient categories.
  public var exclusions: [String]
  /// Size of the encrypted archive file in bytes.
  public var byteSize: Int64

  /// Digest of the ciphertext reopened during generation verification.
  public var verifiedDigest: String?

  /// Creates a non-secret local backup metadata record.
  public init(
    activeFilename: String,
    capturedAt: Date,
    lastVerifiedAt: Date?,
    lastVerificationSucceeded: Bool,
    recordCounts: BackupRecordCounts,
    scope: String = "mac-settings-offline",
    exclusions: [String] = BackupExclusionsManifest.standard.excludedCategories,
    byteSize: Int64
  ) {
    self.activeFilename = activeFilename
    self.capturedAt = capturedAt
    self.lastVerifiedAt = lastVerifiedAt
    self.lastVerificationSucceeded = lastVerificationSucceeded
    self.recordCounts = recordCounts
    self.scope = scope
    self.exclusions = exclusions
    self.byteSize = byteSize
  }
}

/// Persisted post-restore safety hold preventing unintended network, automation, or alerts.
public struct RestoreSafetyHoldState: Codable, Equatable, Sendable {
  /// Server profile UUIDs held from automatic polling, fleet monitoring, or PT writes.
  public var heldProfileIDs: Set<UUID>
  /// RSS feed UUIDs held from automatic polling until reviewed and re-baselined.
  public var heldRSSFeedIDs: Set<UUID>
  /// Restored push channel UUIDs held until destination confirmation or fresh secrets.
  public var heldPushChannelIDs: Set<UUID>
  /// Whether watch folder monitoring and auto-add/trash remain paused until reviewed.
  public var holdWatchFolder: Bool
  /// Whether local notifications and external push notifications remain suppressed.
  public var holdOutgoingNotifications: Bool
  /// True when the persisted safety hold could not be decoded and failed closed.
  public var holdAllAfterCorruptState: Bool
  /// Timestamp when the restore committed and activated this hold.
  public var restoredAt: Date?
  /// Items requiring credential re-entry before re-enabling connections or automations.
  public var credentialsRequiringReentry: [CredentialReentryItem]

  /// Default empty state with no active holds.
  public static let inactive = RestoreSafetyHoldState()

  /// Creates a post-restore safety hold state.
  public init(
    heldProfileIDs: Set<UUID> = [],
    heldRSSFeedIDs: Set<UUID> = [],
    heldPushChannelIDs: Set<UUID> = [],
    holdWatchFolder: Bool = false,
    holdOutgoingNotifications: Bool = false,
    holdAllAfterCorruptState: Bool = false,
    restoredAt: Date? = nil,
    credentialsRequiringReentry: [CredentialReentryItem] = []
  ) {
    self.heldProfileIDs = heldProfileIDs
    self.heldRSSFeedIDs = heldRSSFeedIDs
    self.heldPushChannelIDs = heldPushChannelIDs
    self.holdWatchFolder = holdWatchFolder
    self.holdOutgoingNotifications = holdOutgoingNotifications
    self.holdAllAfterCorruptState = holdAllAfterCorruptState
    self.restoredAt = restoredAt
    self.credentialsRequiringReentry = credentialsRequiringReentry
  }

  private enum CodingKeys: String, CodingKey {
    case heldProfileIDs
    case heldRSSFeedIDs
    case heldPushChannelIDs
    case holdWatchFolder
    case holdOutgoingNotifications
    case holdAllAfterCorruptState
    case restoredAt
    case credentialsRequiringReentry
  }

  /// Decodes persisted safety hold state while preserving backward compatibility for new fields.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    heldProfileIDs = try container.decode(Set<UUID>.self, forKey: .heldProfileIDs)
    heldRSSFeedIDs = try container.decode(Set<UUID>.self, forKey: .heldRSSFeedIDs)
    heldPushChannelIDs =
      try container.decodeIfPresent(Set<UUID>.self, forKey: .heldPushChannelIDs) ?? []
    holdWatchFolder = try container.decode(Bool.self, forKey: .holdWatchFolder)
    holdOutgoingNotifications = try container.decode(Bool.self, forKey: .holdOutgoingNotifications)
    holdAllAfterCorruptState = try container.decode(Bool.self, forKey: .holdAllAfterCorruptState)
    restoredAt = try container.decodeIfPresent(Date.self, forKey: .restoredAt)
    credentialsRequiringReentry = try container.decode(
      [CredentialReentryItem].self, forKey: .credentialsRequiringReentry)
  }

  /// True when any profile, RSS, push channel, watch folder, or notification hold is active.
  public var hasAnyActiveHold: Bool {
    holdAllAfterCorruptState
      || !heldProfileIDs.isEmpty
      || !heldRSSFeedIDs.isEmpty
      || !heldPushChannelIDs.isEmpty
      || holdWatchFolder
      || holdOutgoingNotifications
      || credentialsRequiringReentry.contains { $0.kind == .rssFeedURL }
  }

  /// Returns whether the given server profile is currently held from network activity.
  public func isProfileHeld(_ profileID: UUID) -> Bool {
    holdAllAfterCorruptState || heldProfileIDs.contains(profileID)
  }

  /// Returns whether the given RSS feed still requires URL re-entry or source verification.
  public func hasPendingRSSFeedURLReentry(_ feedID: UUID) -> Bool {
    credentialsRequiringReentry.contains {
      $0.kind == .rssFeedURL && $0.targetID == feedID
    }
  }

  /// RSS feed UUIDs waiting for URL re-entry or explicit local source verification.
  public var pendingRSSFeedURLReentryIDs: Set<UUID> {
    Set(
      credentialsRequiringReentry
        .filter { $0.kind == .rssFeedURL }
        .map(\.targetID)
    )
  }

  /// Returns whether the given RSS feed is currently held from polling.
  public func isRSSFeedHeld(_ feedID: UUID) -> Bool {
    holdAllAfterCorruptState
      || heldRSSFeedIDs.contains(feedID)
      || hasPendingRSSFeedURLReentry(feedID)
  }

  /// Returns whether the given push channel is held pending destination confirmation or secrets.
  public func isPushChannelHeld(_ channelID: UUID) -> Bool {
    holdAllAfterCorruptState || heldPushChannelIDs.contains(channelID)
  }

  /// Loads persisted hold state from `UserDefaults`, failing closed when data is corrupt.
  public static func load(from userDefaults: UserDefaults) -> RestoreSafetyHoldState {
    guard userDefaults.object(forKey: AppPersistenceKeys.restoreSafetyHold) != nil else {
      return .inactive
    }
    guard let data = userDefaults.data(forKey: AppPersistenceKeys.restoreSafetyHold),
      let decoded = try? JSONDecoder().decode(RestoreSafetyHoldState.self, from: data)
    else {
      return RestoreSafetyHoldState(
        holdWatchFolder: true,
        holdOutgoingNotifications: true,
        holdAllAfterCorruptState: true
      )
    }
    return decoded
  }

  /// Retains reviews still pending from earlier imports.
  mutating func retainPendingReviews(from previous: Self) {
    heldProfileIDs.formUnion(previous.heldProfileIDs)
    heldRSSFeedIDs.formUnion(previous.heldRSSFeedIDs)
    heldPushChannelIDs.formUnion(previous.heldPushChannelIDs)
    holdWatchFolder = holdWatchFolder || previous.holdWatchFolder
    holdOutgoingNotifications = holdOutgoingNotifications || previous.holdOutgoingNotifications
    holdAllAfterCorruptState = previous.holdAllAfterCorruptState || holdAllAfterCorruptState
    let newIDs = Set(credentialsRequiringReentry.map(\.id))
    credentialsRequiringReentry += previous.credentialsRequiringReentry.filter {
      !newIDs.contains($0.id)
    }
  }

  /// Persists or clears hold state in `UserDefaults`.
  public func save(to userDefaults: UserDefaults) {
    if !hasAnyActiveHold && credentialsRequiringReentry.isEmpty && restoredAt == nil {
      userDefaults.removeObject(forKey: AppPersistenceKeys.restoreSafetyHold)
      return
    }
    if let data = try? JSONEncoder().encode(self) {
      userDefaults.set(data, forKey: AppPersistenceKeys.restoreSafetyHold)
    }
  }
}
