import Foundation
import OSLog

/// Shared `UserDefaults` persistence keys accessed across GUI, headless Intents, and extensions.
public enum AppPersistenceKeys: Sendable {
  /// Encoded array of configured `ServerProfile` values.
  public static let profiles = "PurePT.serverProfiles"
  /// UUID string of the currently active `ServerProfile`.
  public static let selectedProfileID = "PurePT.selectedProfileID"
  /// Fail-closed boolean flag enforcing PT Safe Mode (`dht/pex/lpd` disabled).
  public static let ptSafeModeEnabled = "PurePT.ptSafeModeEnabled"
  /// Encoded `HitAndRunPolicy` configuration.
  public static let hitAndRunPolicy = "PurePT.hitAndRunPolicy"
  /// Encoded array of configured `TrackerProfile` values.
  public static let trackerProfiles = "PurePT.trackerProfiles"
  /// Preserved raw value copied from an unreadable `trackerProfiles` entry during recovery.
  public static let trackerProfilesUnreadableBackup = "PurePT.trackerProfiles.unreadableBackup"
  /// Persisted `AppLanguageMode` raw string.
  public static let languageMode = AppLanguageMode.userDefaultsKey
  /// Persisted per-torrent re-announce cooldown timestamps for CLI/MCP rate limiting.
  public static let reannounceCooldowns = "PurePT.reannounceCooldowns"
  /// Persisted post-restore safety hold state surviving app relaunches.
  public static let restoreSafetyHold = "PurePT.restoreSafetyHold"
  /// Persisted JSON-encoded map of incoming backup RSS feed UUIDs to local remapped UUIDs.
  public static let restoredRSSFeedIDMap = "PurePT.restoredRSSFeedIDMap"
  /// Persisted polling interval in seconds.
  public static let pollingInterval = "PurePT.pollingInterval"
  /// Persisted fleet polling interval in seconds.
  public static let fleetPollingInterval = "PurePT.fleetPollingInterval"
  /// Persisted flag pausing polling while the app is in the background.
  public static let pausePollingInBackground = "PurePT.pausePollingInBackground"
  /// Persisted confirmation toggle before removing torrents.
  public static let confirmBeforeDelete = "PurePT.confirmBeforeDelete"
  /// Persisted JSON-encoded `ReclaimCriteria`.
  public static let reclaimCriteria = "PurePT.reclaimCriteria"
  /// Persisted JSON-encoded `WatchFolderSettings`.
  public static let watchFolderSettings = "PurePT.watchFolderSettings"
  /// Persisted JSON-encoded `NotificationSettings`.
  public static let notificationSettings = "PurePT.notificationSettings"
  /// Persisted JSON-encoded `PushNotificationSettings`.
  public static let pushNotificationSettings = "PurePT.pushNotificationSettings"
  /// Persisted JSON-encoded `TrackerQuotaAlertPolicy`.
  public static let trackerQuotaAlertPolicy = "PurePT.trackerQuotaAlertPolicy"
  /// Persisted menu bar display mode raw string.
  public static let menuBarDisplayMode = "PurePT.menuBarDisplayMode"
  /// Persisted appearance mode raw string.
  public static let appearanceMode = "PurePT.appearanceMode"
  /// Persisted sidebar sparkline expanded toggle.
  public static let isSidebarSparklineExpanded = "PurePT.isSidebarSparklineExpanded"
  /// Persisted sidebar trackers expanded toggle.
  public static let isSidebarTrackersExpanded = "PurePT.isSidebarTrackersExpanded"
  /// Persisted sidebar labels expanded toggle.
  public static let isSidebarLabelsExpanded = "PurePT.isSidebarLabelsExpanded"
  /// Persisted torrent view mode raw string.
  public static let torrentViewMode = "PurePT.torrentViewMode"
  /// Persisted card density raw string.
  public static let cardDensity = "PurePT.cardDensity"
  /// Persisted dock badge mode raw string.
  public static let dockBadgeMode = "PurePT.dockBadgeMode"
  /// Persisted automatic update check toggle.
  public static let autoCheckForUpdates = "PurePT.autoCheckForUpdates"
  /// Persisted update check frequency raw string.
  public static let updateCheckFrequency = "PurePT.updateCheckFrequency"
  /// Persisted onboarding completion toggle.
  public static let hasCompletedOnboarding = "PurePT.hasCompletedOnboarding"
  /// Profile explicitly chosen after losing multi-server access.
  public static let mobileFreeProfileID = "PurePT.mobileFreeProfileID"
  /// Persisted credential-free Mobile Pro entitlement snapshot.
  public static let mobileProEntitlementSnapshot = "PurePT.mobileProEntitlementSnapshot"
  /// Persisted array of `MobileAutoCategoryRule` values for iPhone and iPad imports.
  public static let mobileAutoCategoryRules = "PurePT.mobileAutoCategoryRules"
  /// Persisted credential-free state mirrored for the iOS/iPadOS Share Extension.
  public static let mobileShareExtensionState = "PurePT.mobileShareExtensionState"
}

/// Thread-safe `Sendable` wrapper for `UserDefaults` (documented thread-safe by Apple).
public final class UserDefaultsBox: @unchecked Sendable {
  /// Underlying `UserDefaults` instance.
  public let defaults: UserDefaults
  /// Optional suite name used to isolate cross-process helper state files.
  public let suiteName: String?

  /// Wraps a `UserDefaults` store for `Sendable` injection.
  public init(_ defaults: UserDefaults, suiteName: String? = nil) {
    self.defaults = defaults
    self.suiteName = suiteName
  }
}

/// Errors thrown by `PurePTStore` with sensitive secrets and URLs strictly redacted.
public enum PurePTStoreError: LocalizedError, Equatable, Sendable {
  /// No server profiles are available.
  case noServerProfiles
  /// No stored server profile matched the provided identifier or query.
  case profileNotFound(String)
  /// Multiple stored server profiles matched the ambiguous query.
  case ambiguousProfileName(name: String, matches: [String])
  /// Reading a server profile credential from secure storage failed.
  case credentialLoadFailed(profileName: String, detail: String)
  /// Writing a server profile credential to secure storage failed.
  case credentialSaveFailed(profileName: String, detail: String)
  /// Deleting a server profile credential from secure storage failed.
  case credentialDeleteFailed(profileName: String, detail: String)
  /// Decoding persisted configuration data failed.
  case decodingFailed(String)
  /// Encoding persisted configuration data failed.
  case encodingFailed(String)

  /// Localized human-readable description with sensitive values redacted.
  public var errorDescription: String? {
    switch self {
    case .noServerProfiles:
      return L10n.string("No server profiles are configured in PurePT.")
    case .profileNotFound(let query):
      return L10n.format(
        "Could not find a server profile matching \"%@\".",
        SensitiveTextRedactor.redactSensitiveText(query)
      )
    case .ambiguousProfileName(let name, let matches):
      let redactedMatches = matches.map { SensitiveTextRedactor.redactSensitiveText($0) }
      return L10n.format(
        "Multiple server profiles match \"%@\": %@.",
        SensitiveTextRedactor.redactSensitiveText(name),
        redactedMatches.joined(separator: ", ")
      )
    case .credentialLoadFailed(let profileName, let detail):
      return L10n.format(
        "Could not load Keychain credentials for %@: %@",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .credentialSaveFailed(let profileName, let detail):
      return L10n.format(
        "Could not save Keychain credentials for %@: %@",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .credentialDeleteFailed(let profileName, let detail):
      return L10n.format(
        "Could not delete Keychain credentials for %@: %@",
        SensitiveTextRedactor.redactSensitiveText(profileName),
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .decodingFailed(let detail):
      return L10n.format(
        "Could not read saved server profiles: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .encodingFailed(let detail):
      return SensitiveTextRedactor.redactSensitiveText(detail)
    }
  }
}

/// Controls how `PurePTStore.upsertProfile` updates stored secure credentials.
public enum ProfileCredentialUpdate: Equatable, Sendable {
  /// Saves `profile.password` when non-empty and keeps existing credentials when empty.
  case keep
  /// Replaces the stored credential with `profile.password`, clearing it when empty.
  case set
  /// Explicitly removes any stored credential for the profile.
  case clear
}

/// Result of loading persisted server profiles and migrating legacy Keychain credentials.
public struct ProfileLoadResult: Equatable, Sendable {
  /// Loaded server profiles with credentials hydrated when available.
  public let profiles: [ServerProfile]
  /// Profile IDs whose legacy plaintext passwords could not yet be migrated to secure storage.
  public let pendingMigrationIDs: Set<UUID>
  /// Profile IDs whose credential lookup failed during load.
  public let failedLoadIDs: Set<UUID>
  /// Classified Keychain access failures keyed by profile ID.
  public let failedLoadsByID: [UUID: KeychainAccessFailure]

  /// Creates a profile load summary.
  public init(
    profiles: [ServerProfile],
    pendingMigrationIDs: Set<UUID>,
    failedLoadIDs: Set<UUID>,
    failedLoadsByID: [UUID: KeychainAccessFailure] = [:]
  ) {
    self.profiles = profiles
    self.pendingMigrationIDs = pendingMigrationIDs
    self.failedLoadIDs = failedLoadIDs
    self.failedLoadsByID = failedLoadsByID
  }
}

/// Shared persistence boundary for server profiles, credentials, PT Safe Mode, and H&R policy.
public struct PurePTStore: Sendable {
  /// Primary macOS application bundle identifier used for shared `UserDefaults`.
  public static let appBundleIdentifier = "com.purept.app"
  /// Shared App Group identifier for sandboxed WidgetKit and companion extensions.
  public static let sharedAppGroupIdentifier = "group.com.purept.shared"
  /// Environment variable overriding the `UserDefaults` suite name for CLI/MCP runs.
  public static let defaultsSuiteEnvKey = "PUREPT_DEFAULTS_SUITE"
  /// Environment variable overriding the App Group identifier used for WidgetKit snapshots.
  public static let appGroupEnvKey = "PUREPT_APP_GROUP"
  /// Info.plist key advertising a resolved App Group identifier for WidgetKit snapshot sharing.
  public static let infoPlistAppGroupKey = "PurePTAppGroupIdentifier"

  private static let logger = Logger(subsystem: "PurePT", category: "Store")
  static let persistenceLock = NSRecursiveLock()

  private let defaultsBox: UserDefaultsBox
  private let credentialStore: any CredentialStoring

  /// Resolves the active App Group identifier from environment, entitlements, or Info.plist.
  public static func resolveAppGroupIdentifier(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    infoDictionary: [String: Any]? = nil,
    entitledGroups: [String]? = nil
  ) -> String {
    if let rawEnv = environment[appGroupEnvKey] {
      let envGroup = rawEnv.trimmingCharacters(in: .whitespacesAndNewlines)
      if !envGroup.isEmpty && !envGroup.contains("$(") {
        return envGroup
      }
    }

    let groups = entitledGroups ?? currentProcessEntitledApplicationGroups()
    for rawGroup in groups {
      let group = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !group.isEmpty, !group.contains("$(") else { continue }
      if group == sharedAppGroupIdentifier || group.hasSuffix(".\(sharedAppGroupIdentifier)") {
        return group
      }
    }

    let resolvedInfo = infoDictionary ?? Bundle.main.infoDictionary
    if let rawPlistGroup = resolvedInfo?[infoPlistAppGroupKey] as? String {
      let plistGroup = rawPlistGroup.trimmingCharacters(in: .whitespacesAndNewlines)
      if !plistGroup.isEmpty && !plistGroup.contains("$(") {
        return plistGroup
      }
    }

    return sharedAppGroupIdentifier
  }

  private static func currentProcessEntitledApplicationGroups() -> [String] {
    CorePlatformAdapter.entitlementStringArray(forKey: "com.apple.security.application-groups")
  }

  /// Creates a store backed by the shared PurePT app `UserDefaults` suite and Keychain.
  public static func makeSharedAppStore(
    suiteName: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    credentialStore: any CredentialStoring = KeychainCredentialStore()
  ) -> PurePTStore {
    let explicitSuite = suiteName?.trimmingCharacters(in: .whitespacesAndNewlines)
    let envSuite = environment[defaultsSuiteEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedSuite =
      (explicitSuite?.isEmpty == false ? explicitSuite : nil)
      ?? (envSuite?.isEmpty == false ? envSuite : nil)
      ?? appBundleIdentifier

    if resolvedSuite == appBundleIdentifier,
      Bundle.main.bundleIdentifier == appBundleIdentifier
    {
      return PurePTStore(
        defaultsBox: UserDefaultsBox(.standard, suiteName: resolvedSuite),
        credentialStore: credentialStore
      )
    }

    let defaults = UserDefaults(suiteName: resolvedSuite) ?? .standard
    return PurePTStore(
      defaultsBox: UserDefaultsBox(defaults, suiteName: resolvedSuite),
      credentialStore: credentialStore
    )
  }

  /// Creates a store backed by the given `UserDefaults` and `CredentialStoring` implementation.
  public init(
    userDefaults: UserDefaults = .standard,
    credentialStore: any CredentialStoring = KeychainCredentialStore()
  ) {
    self.defaultsBox = UserDefaultsBox(userDefaults)
    self.credentialStore = credentialStore
  }

  /// Creates a store backed by a shared App Group `UserDefaults` suite.
  public init?(
    suiteName: String,
    credentialStore: any CredentialStoring = KeychainCredentialStore()
  ) {
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return nil
    }
    self.defaultsBox = UserDefaultsBox(defaults, suiteName: suiteName)
    self.credentialStore = credentialStore
  }

  private init(
    defaultsBox: UserDefaultsBox,
    credentialStore: any CredentialStoring
  ) {
    self.defaultsBox = defaultsBox
    self.credentialStore = credentialStore
  }

  /// Shared `UserDefaults` box backing this store.
  public var userDefaultsBox: UserDefaultsBox {
    defaultsBox
  }

  /// Loads stored server profiles from `UserDefaults`, falling back to `.defaultLocal`.
  public func loadStoredProfiles() -> [ServerProfile] {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    do {
      let decoded = try loadPersistedProfilesStrict()
      return decoded.isEmpty ? [.defaultLocal] : decoded
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to decode stored server profiles: \(redacted, privacy: .public)")
      return [.defaultLocal]
    }
  }

  /// Loads profiles, migrates legacy plaintext passwords into secure storage, and hydrates secrets.
  public func loadProfilesWithCredentials() -> ProfileLoadResult {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    do {
      let result = try loadPersistedProfilesWithCredentials()
      if result.profiles.isEmpty {
        return ProfileLoadResult(
          profiles: [.defaultLocal],
          pendingMigrationIDs: [],
          failedLoadIDs: []
        )
      }
      return result
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error(
        "Failed to decode stored server profiles for credentials: \(redacted, privacy: .public)"
      )
      return ProfileLoadResult(
        profiles: [.defaultLocal],
        pendingMigrationIDs: [],
        failedLoadIDs: []
      )
    }
  }

  /// Strictly loads persisted server profiles and hydrates credentials without default fallbacks.
  ///
  /// Returns an empty `ProfileLoadResult` when no profiles are persisted, and throws
  /// `PurePTStoreError.decodingFailed` when stored JSON is corrupt.
  public func loadPersistedProfilesWithCredentials() throws -> ProfileLoadResult {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.profiles) else {
      return ProfileLoadResult(profiles: [], pendingMigrationIDs: [], failedLoadIDs: [])
    }

    var decoded: [ServerProfile]
    do {
      decoded = try JSONDecoder().decode([ServerProfile].self, from: data)
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    guard !decoded.isEmpty else {
      return ProfileLoadResult(profiles: [], pendingMigrationIDs: [], failedLoadIDs: [])
    }

    let hadLegacyPasswordKey = Self.containsLegacyPasswordKey(in: data)
    var pendingMigrationIDs = Set<UUID>()
    var failedLoadIDs = Set<UUID>()
    var failedLoadsByID: [UUID: KeychainAccessFailure] = [:]

    for index in decoded.indices {
      let profileID = decoded[index].id
      if !decoded[index].password.isEmpty {
        do {
          try credentialStore.savePassword(decoded[index].password, for: profileID)
        } catch {
          pendingMigrationIDs.insert(profileID)
          let idString = profileID.uuidString
          let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          Self.logger.error(
            "Migrate credential (\(idString, privacy: .public)): \(errorDesc, privacy: .public)"
          )
        }
      } else {
        do {
          if let storedPassword = try credentialStore.loadPassword(for: profileID) {
            decoded[index].password = storedPassword
          }
        } catch {
          failedLoadIDs.insert(profileID)
          if let failure = KeychainAccessFailure.classify(error) {
            failedLoadsByID[profileID] = failure
          }
          let idString = profileID.uuidString
          let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          Self.logger.error(
            "Load credential (\(idString, privacy: .public)): \(errorDesc, privacy: .public)"
          )
        }
      }
    }

    if hadLegacyPasswordKey && pendingMigrationIDs.isEmpty,
      let scrubbedData = try? JSONEncoder().encode(decoded)
    {
      defaultsBox.defaults.set(scrubbedData, forKey: AppPersistenceKeys.profiles)
    }

    return ProfileLoadResult(
      profiles: decoded,
      pendingMigrationIDs: pendingMigrationIDs,
      failedLoadIDs: failedLoadIDs,
      failedLoadsByID: failedLoadsByID
    )
  }

  /// Persists server profiles to `UserDefaults`, scrubbing passwords unless pending migration.
  public func saveProfiles(
    _ profiles: [ServerProfile],
    pendingMigrationIDs: Set<UUID> = []
  ) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let data: Data
    do {
      data = try JSONEncoder().encode(profiles)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }

    if pendingMigrationIDs.isEmpty {
      defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.profiles)
      return
    }

    guard var rawProfiles = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      throw PurePTStoreError.encodingFailed("Failed to serialize profile migration payload.")
    }
    let passwordsByID = Dictionary(
      profiles.map { ($0.id.uuidString, $0.password) },
      uniquingKeysWith: { first, second in !first.isEmpty ? first : second }
    )
    for index in rawProfiles.indices {
      if let idString = rawProfiles[index]["id"] as? String,
        let uuid = UUID(uuidString: idString),
        pendingMigrationIDs.contains(uuid),
        let password = passwordsByID[idString],
        !password.isEmpty
      {
        rawProfiles[index]["password"] = password
      }
    }
    do {
      let preservedData = try JSONSerialization.data(withJSONObject: rawProfiles)
      defaultsBox.defaults.set(preservedData, forKey: AppPersistenceKeys.profiles)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  /// Inserts or updates a server profile and updates its secure credential according to policy.
  public func upsertProfile(
    _ profile: ServerProfile,
    credentialUpdate: ProfileCredentialUpdate = .keep
  ) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    var profiles = try loadPersistedProfilesStrict()

    do {
      switch credentialUpdate {
      case .keep:
        if !profile.password.isEmpty {
          try credentialStore.savePassword(profile.password, for: profile.id)
        }
      case .set:
        if profile.password.isEmpty {
          try credentialStore.deletePassword(for: profile.id)
        } else {
          try credentialStore.savePassword(profile.password, for: profile.id)
        }
      case .clear:
        try credentialStore.deletePassword(for: profile.id)
      }
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw PurePTStoreError.credentialSaveFailed(
        profileName: profile.name,
        detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
      )
    }

    var persistedProfile = profile
    var pendingMigrationIDs = migrateOrPreserveLegacyPasswords(
      in: profiles,
      excluding: persistedProfile.id
    )

    if credentialUpdate == .clear {
      persistedProfile.password = ""
    }
    if let existingIndex = profiles.firstIndex(where: { $0.id == persistedProfile.id }) {
      let existing = profiles[existingIndex]
      if credentialUpdate == .keep && persistedProfile.password.isEmpty
        && !existing.password.isEmpty
      {
        do {
          try credentialStore.savePassword(existing.password, for: existing.id)
        } catch {
          persistedProfile.password = existing.password
          pendingMigrationIDs.insert(persistedProfile.id)
          let idString = existing.id.uuidString
          let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
          Self.logger.error(
            "Preserve credential (\(idString, privacy: .public)): \(errorDesc, privacy: .public)"
          )
        }
      }
      profiles[existingIndex] = persistedProfile
    } else {
      profiles.append(persistedProfile)
    }
    try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
  }

  /// Removes a server profile and its stored credential, updating the selected profile if needed.
  public func deleteProfile(id: UUID) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    var profiles = try loadPersistedProfilesStrict()
    guard let removeIndex = profiles.firstIndex(where: { $0.id == id }) else {
      throw PurePTStoreError.profileNotFound(id.uuidString)
    }
    profiles.remove(at: removeIndex)
    if profiles.isEmpty {
      defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.profiles)
    } else {
      let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(in: profiles, excluding: id)
      try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
    }

    if selectedProfileID() == id {
      if let next = profiles.first {
        setSelectedProfileID(next.id)
      } else {
        defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.selectedProfileID)
      }
    }

    do {
      try credentialStore.deletePassword(for: id)
    } catch {
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      Self.logger.error(
        "Failed to delete RPC credential from Keychain: \(errorDesc, privacy: .public)"
      )
    }
  }

  private static let pendingReplacementKey = "PurePT.pendingReplacementCredential"

  private static var cleanupError: SingleServerSaveError {
    .persistenceFailed(
      L10n.string("Could not clean up the previous replacement in Keychain. Retry later."))
  }

  /// Uses the persisted profile list as the commit point to clean up interrupted replacements.
  ///
  /// When exactly one of the two IDs survives in `profiles`, the absent ID's credential is deleted.
  /// Never infer the survivor from selection.
  func retryReplacementCleanup() {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let defaults = defaultsBox.defaults
    guard let pair = defaults.stringArray(forKey: Self.pendingReplacementKey),
      pair.count == 2, let oldID = UUID(uuidString: pair[0]),
      let newID = UUID(uuidString: pair[1]), oldID != newID,
      let profiles = try? loadPersistedProfilesStrict()
    else { return }

    let hasOld = profiles.contains(where: { $0.id == oldID })
    let hasNew = profiles.contains(where: { $0.id == newID })
    guard hasOld != hasNew else { return }
    let survivor = hasOld ? oldID : newID
    let absent = hasOld ? newID : oldID

    if profiles.count == 1 || selectedProfileID() == absent {
      setSelectedProfileID(survivor)
    }
    guard defaults.synchronize() else { return }
    do {
      try credentialStore.deletePassword(for: absent)
      defaults.removeObject(forKey: Self.pendingReplacementKey)
    } catch {
      // Keep both IDs for the next load. Active servers remain usable.
    }
  }

  private func finishPendingReplacement() throws {
    retryReplacementCleanup()
    guard defaultsBox.defaults.object(forKey: Self.pendingReplacementKey) == nil else {
      throw Self.cleanupError
    }
  }

  private enum PendingMembershipChange: Codable {
    case add(UUID)
    case remove(UUID)
  }

  private static let membershipKey = "PurePT.pendingServerMembership"

  /// Record only the affected ID before crossing the Keychain boundary.
  private func beginMembershipChange(_ change: PendingMembershipChange) throws {
    let defaults = defaultsBox.defaults
    defaults.set(try JSONEncoder().encode(change), forKey: Self.membershipKey)
    guard defaults.synchronize() else {
      defaults.removeObject(forKey: Self.membershipKey)
      throw Self.cleanupError
    }
  }

  private func finishMembershipChange() {
    let defaults = defaultsBox.defaults
    if defaults.synchronize() {
      defaults.removeObject(forKey: Self.membershipKey)
      defaults.synchronize()
    }
  }

  /// Recover adds by metadata presence and confirmed removals by credential absence.
  func recoverMembershipChange() throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let defaults = defaultsBox.defaults
    guard let data = defaults.data(forKey: Self.membershipKey) else { return }
    var profiles = try loadPersistedProfilesStrict()
    switch try JSONDecoder().decode(PendingMembershipChange.self, from: data) {
    case .add(let id):
      if !profiles.contains(where: { $0.id == id }) {
        try credentialStore.deletePassword(for: id)
      }
    case .remove(let id):
      if let removeIndex = profiles.firstIndex(where: { $0.id == id }),
        try !hasStoredCredential(for: id)
      {
        profiles.remove(at: removeIndex)
        if profiles.isEmpty {
          defaults.removeObject(forKey: AppPersistenceKeys.profiles)
          defaults.removeObject(forKey: AppPersistenceKeys.selectedProfileID)
        } else {
          let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(in: profiles, excluding: id)
          try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
          if selectedProfileID() == id, let next = profiles.first {
            setSelectedProfileID(next.id)
          }
        }
      }
    }
    finishMembershipChange()
    guard defaults.object(forKey: Self.membershipKey) == nil else { throw Self.cleanupError }
  }

  private struct PendingEdit: Codable {
    // ServerProfile encoding omits the password. Only Keychain holds the comparison value.
    let profile: ServerProfile
    let stagedPasswordID: UUID?
  }

  private static let pendingEditKey = "PurePT.pendingServerEdit"

  /// Finish the metadata update only if the credential write reached the original UUID.
  func recoverPendingEdit(requireCleanup: Bool = true) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let defaults = defaultsBox.defaults
    guard let data = defaults.data(forKey: Self.pendingEditKey) else { return }
    let edit = try JSONDecoder().decode(PendingEdit.self, from: data)
    var profiles = try loadPersistedProfilesStrict()
    guard let index = profiles.firstIndex(where: { $0.id == edit.profile.id }),
      edit.stagedPasswordID != edit.profile.id
    else { throw Self.cleanupError }

    let current = try credentialStore.loadPassword(for: edit.profile.id) ?? ""
    let applied: Bool
    if let id = edit.stagedPasswordID {
      let staged = try credentialStore.loadPassword(for: id)
      applied = staged.map { $0.utf8.elementsEqual(current.utf8) } ?? false
    } else {
      applied = current.isEmpty
    }
    if applied {
      profiles[index] = edit.profile
      let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(
        in: profiles,
        excluding: edit.profile.id
      )
      try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
    }
    // A committed profile remains usable while cleanup is retried. Never overwrite a live journal.
    do {
      try clearPendingEdit(edit)
    } catch {
      if requireCleanup { throw error }
    }
  }

  private func clearPendingEdit(_ edit: PendingEdit) throws {
    let defaults = defaultsBox.defaults
    guard defaults.synchronize() else { throw Self.cleanupError }
    if let id = edit.stagedPasswordID {
      try credentialStore.deletePassword(for: id)
    }
    defaults.removeObject(forKey: Self.pendingEditKey)
    guard defaults.synchronize() else { throw Self.cleanupError }
  }

  private func editSingleServer(
    _ original: ServerProfile, with candidate: ServerProfile, migratingLegacyPassword: Bool
  ) throws {
    try editProfileInList(
      at: 0,
      in: [original],
      original: original,
      with: candidate,
      migratingLegacyPassword: migratingLegacyPassword
    )
  }

  private func editProfileInList(
    at index: Int,
    in profiles: [ServerProfile],
    original: ServerProfile,
    with candidate: ServerProfile,
    migratingLegacyPassword: Bool
  ) throws {
    var updatedProfiles = profiles
    updatedProfiles[index] = candidate
    let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(
      in: updatedProfiles,
      excluding: candidate.id
    )
    if original.password.utf8.elementsEqual(candidate.password.utf8) {
      // A legacy plaintext password still has to migrate before metadata can be scrubbed.
      if migratingLegacyPassword {
        try credentialStore.savePassword(candidate.password, for: candidate.id)
      }
      try saveProfiles(updatedProfiles, pendingMigrationIDs: pendingMigrationIDs)
      return
    }
    let defaults = defaultsBox.defaults
    let edit = PendingEdit(
      profile: candidate, stagedPasswordID: candidate.password.isEmpty ? nil : UUID())
    defaults.set(try JSONEncoder().encode(edit), forKey: Self.pendingEditKey)
    guard defaults.synchronize() else {
      defaults.removeObject(forKey: Self.pendingEditKey)
      throw Self.cleanupError
    }
    do {
      if let id = edit.stagedPasswordID {
        try credentialStore.savePassword(candidate.password, for: id)
        if let keychain = credentialStore as? KeychainCredentialStore {
          try keychain.updatePasswordWithoutReset(candidate.password, for: candidate.id)
        } else {
          try credentialStore.savePassword(candidate.password, for: candidate.id)
        }
      } else {
        try credentialStore.deletePassword(for: candidate.id)
      }
    } catch {
      try clearPendingEdit(edit)
      throw PurePTStoreError.credentialSaveFailed(
        profileName: original.name, detail: error.localizedDescription)
    }
    try saveProfiles(updatedProfiles, pendingMigrationIDs: pendingMigrationIDs)
    // The edit is committed. Retain the journal if temporary credential cleanup needs a retry.
    try? clearPendingEdit(edit)
  }

  /// Verifies and commits a single-server or multi-server save under `persistenceLock`.
  func saveMobileServer(
    _ candidate: ServerProfile,
    mode: SingleServerSaveMode,
    existingProfile: ServerProfile?,
    credentialUpdate: ProfileCredentialUpdate,
    allowMultipleProfiles: Bool,
    selectAddedProfile: Bool
  ) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    try recoverMembershipChange()
    try recoverPendingEdit()
    let profiles = try loadPersistedProfilesStrict()
    let changed = SingleServerSaveError.persistenceFailed(
      L10n.string("The server configuration changed while testing. Please try again."))

    switch mode {
    case .add:
      if !profiles.isEmpty && !allowMultipleProfiles {
        throw SingleServerSaveError.proRequired
      }
      try finishPendingReplacement()
      if !candidate.password.isEmpty {
        try beginMembershipChange(.add(candidate.id))
      }
      do {
        try upsertProfile(candidate, credentialUpdate: credentialUpdate)
      } catch let error as PurePTStoreError {
        if case .credentialSaveFailed = error { finishMembershipChange() }
        throw error
      }
      if profiles.isEmpty || selectAddedProfile {
        setSelectedProfileID(candidate.id)
      }
      if !candidate.password.isEmpty { finishMembershipChange() }

    case .edit(let id):
      guard let index = profiles.firstIndex(where: { $0.id == id }),
        let expected = existingProfile
      else { throw changed }
      let current = profiles[index]
      let stored = try loadingCredentialIfNeeded(for: current)
      guard stored == expected, stored.password.utf8.elementsEqual(expected.password.utf8),
        credentialUpdate != .keep || stored.password.utf8.elementsEqual(candidate.password.utf8)
      else { throw changed }
      try editProfileInList(
        at: index,
        in: profiles,
        original: stored,
        with: candidate,
        migratingLegacyPassword: !current.password.isEmpty
      )
      if profiles.count == 1 || selectedProfileID() == id {
        setSelectedProfileID(candidate.id)
      }

    case .replace(let id):
      guard let index = profiles.firstIndex(where: { $0.id == id }),
        let expected = existingProfile
      else { throw changed }
      let current = profiles[index]
      let stored = try loadingCredentialIfNeeded(for: current)
      guard stored == expected, stored.password.utf8.elementsEqual(expected.password.utf8)
      else { throw changed }
      try finishPendingReplacement()
      try replaceProfileInList(at: index, in: profiles, original: current, with: candidate)
    }
  }

  /// Verify the editor snapshot and commit under the same lock after asynchronous testing.
  func saveSingleServer(
    _ candidate: ServerProfile,
    mode: SingleServerSaveMode,
    existingProfile: ServerProfile?,
    credentialUpdate: ProfileCredentialUpdate
  ) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    try recoverMembershipChange()
    try recoverPendingEdit()
    let profiles = try loadPersistedProfilesStrict()
    let changed = SingleServerSaveError.persistenceFailed(
      L10n.string("The server configuration changed while testing. Please try again."))
    switch mode {
    case .add:
      guard profiles.isEmpty else { throw changed }
    case .edit(let id), .replace(let id):
      guard profiles.count == 1, let current = profiles.first, current.id == id,
        let expected = existingProfile
      else { throw changed }
      // Empty is a real password snapshot. A failed read must throw, never compare as empty.
      let stored = try loadingCredentialIfNeeded(for: current)
      guard stored == expected, stored.password.utf8.elementsEqual(expected.password.utf8),
        credentialUpdate != .keep || stored.password.utf8.elementsEqual(candidate.password.utf8)
      else { throw changed }
      if case .edit = mode {
        try editSingleServer(
          stored, with: candidate, migratingLegacyPassword: !current.password.isEmpty)
        setSelectedProfileID(candidate.id)
        return
      }
    }

    if case .replace = mode {
      try finishPendingReplacement()
      try replaceSingleServer(profiles[0], with: candidate)
    } else {
      if !candidate.password.isEmpty {
        try beginMembershipChange(.add(candidate.id))
      }
      do {
        try upsertProfile(candidate, credentialUpdate: credentialUpdate)
      } catch let error as PurePTStoreError {
        if case .credentialSaveFailed = error { finishMembershipChange() }
        throw error
      }
      setSelectedProfileID(candidate.id)
      if !candidate.password.isEmpty { finishMembershipChange() }
    }
  }

  /// Flush the profile choice before deleting either password, including on rollback.
  ///
  /// Called under persistenceLock. Recovery needs only the two profile IDs.
  private func replaceSingleServer(_ original: ServerProfile, with candidate: ServerProfile) throws
  {
    try replaceProfileInList(at: 0, in: [original], original: original, with: candidate)
  }

  private func replaceProfileInList(
    at index: Int,
    in profiles: [ServerProfile],
    original: ServerProfile,
    with candidate: ServerProfile
  ) throws {
    let defaults = defaultsBox.defaults
    guard let originalData = defaults.data(forKey: AppPersistenceKeys.profiles) else {
      throw PurePTStoreError.noServerProfiles
    }
    let previousSelectedID = selectedProfileID()
    var updatedProfiles = profiles
    updatedProfiles[index] = candidate
    let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(
      in: updatedProfiles,
      excluding: candidate.id
    )
    defaults.set(
      [original.id.uuidString, candidate.id.uuidString], forKey: Self.pendingReplacementKey)
    guard defaults.synchronize() else {
      defaults.removeObject(forKey: Self.pendingReplacementKey)
      throw Self.cleanupError
    }
    if !candidate.password.isEmpty {
      do {
        try credentialStore.savePassword(candidate.password, for: candidate.id)
      } catch {
        defaults.removeObject(forKey: Self.pendingReplacementKey)
        throw PurePTStoreError.credentialSaveFailed(
          profileName: candidate.name, detail: error.localizedDescription)
      }
    }

    try saveProfiles(updatedProfiles, pendingMigrationIDs: pendingMigrationIDs)
    if profiles.count == 1 || previousSelectedID == original.id {
      setSelectedProfileID(candidate.id)
    }
    do {
      guard defaults.synchronize() else { throw Self.cleanupError }
      try credentialStore.deletePassword(for: original.id)
    } catch {
      let primary = PurePTStoreError.credentialDeleteFailed(
        profileName: original.name, detail: error.localizedDescription)
      defaults.set(originalData, forKey: AppPersistenceKeys.profiles)
      if let previousSelectedID {
        setSelectedProfileID(previousSelectedID)
      } else if profiles.count == 1 {
        setSelectedProfileID(original.id)
      } else {
        defaults.removeObject(forKey: AppPersistenceKeys.selectedProfileID)
      }
      do {
        guard defaults.synchronize() else { throw Self.cleanupError }
        if !candidate.password.isEmpty {
          try credentialStore.deletePassword(for: candidate.id)
        }
        defaults.removeObject(forKey: Self.pendingReplacementKey)
      } catch {
        throw SingleServerSaveError.persistenceFailed(
          L10n.format(
            "%@ (Rollback also failed: %@)", primary.localizedDescription,
            error.localizedDescription))
      }
      throw primary
    }
    defaults.removeObject(forKey: Self.pendingReplacementKey)
  }

  /// Removes a server profile only after deleting its associated Keychain credential succeeds.
  ///
  /// Throws `PurePTStoreError.credentialDeleteFailed` if Keychain removal fails so metadata stays
  /// intact for retry without leaving an orphaned secret behind.
  public func deleteProfileRemovingCredentialStrict(id: UUID) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    try recoverMembershipChange()
    try recoverPendingEdit()
    var profiles = try loadPersistedProfilesStrict()
    guard let removeIndex = profiles.firstIndex(where: { $0.id == id }) else {
      throw PurePTStoreError.profileNotFound(id.uuidString)
    }
    try finishPendingReplacement()
    let target = profiles[removeIndex]
    try beginMembershipChange(.remove(id))

    do {
      try credentialStore.deletePassword(for: id)
    } catch {
      finishMembershipChange()
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw PurePTStoreError.credentialDeleteFailed(
        profileName: target.name,
        detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
      )
    }

    profiles.remove(at: removeIndex)
    if profiles.isEmpty {
      defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.profiles)
      defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.selectedProfileID)
      finishMembershipChange()
    } else {
      let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(in: profiles, excluding: id)
      try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
      if selectedProfileID() == id, let next = profiles.first {
        setSelectedProfileID(next.id)
      }
      finishMembershipChange()
    }
  }

  /// Returns whether a non-empty credential is stored in Keychain for `profileID`.
  public func hasStoredCredential(for profileID: UUID) throws -> Bool {
    guard let password = try credentialStore.loadPassword(for: profileID) else {
      return false
    }
    return !password.isEmpty
  }

  private func migrateOrPreserveLegacyPasswords(
    in profiles: [ServerProfile],
    excluding excludedID: UUID? = nil
  ) -> Set<UUID> {
    var pendingIDs = Set<UUID>()
    for other in profiles where other.id != excludedID && !other.password.isEmpty {
      do {
        try credentialStore.savePassword(other.password, for: other.id)
      } catch {
        pendingIDs.insert(other.id)
        let idString = other.id.uuidString
        let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        Self.logger.error(
          "Migrate credential (\(idString, privacy: .public)): \(errorDesc, privacy: .public)"
        )
      }
    }
    return pendingIDs
  }

  /// Returns the selected profile ID when present in `profiles`, or the first profile ID.
  public func activeProfileID(in profiles: [ServerProfile]) -> UUID {
    if let savedID = selectedProfileID(), profiles.contains(where: { $0.id == savedID }) {
      return savedID
    }
    return profiles.first?.id ?? ServerProfile.defaultLocal.id
  }

  /// Returns the persisted `selectedProfileID` UUID if valid.
  public func selectedProfileID() -> UUID? {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    return defaultsBox.defaults.string(forKey: AppPersistenceKeys.selectedProfileID)
      .flatMap(UUID.init(uuidString:))
  }

  /// Persists the active server profile ID.
  public func setSelectedProfileID(_ id: UUID) {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    defaultsBox.defaults.set(id.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
  }

  /// Returns true when a profile with `id` is stored.
  public func hasStoredProfile(id: UUID) -> Bool {
    loadStoredProfiles().contains { $0.id == id }
  }

  enum ReadOnlySelection {
    case empty
    case selectionRequired
    case unavailable
    case selected(ServerProfile)
  }

  // Snapshot selection and its credential under one lock. Only the app may finish
  // interrupted writes or migrate plaintext credentials.
  func readOnlySelection() throws -> ReadOnlySelection {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let defaults = defaultsBox.defaults
    let pending = [Self.pendingReplacementKey, Self.membershipKey, Self.pendingEditKey]
    guard pending.allSatisfy({ defaults.object(forKey: $0) == nil }) else {
      return .unavailable
    }
    let profiles = try loadPersistedProfilesStrict()
    guard !profiles.isEmpty else { return .empty }
    let selectedID = selectedProfileID()
    let matching = profiles.count == 1 ? profiles : profiles.filter { $0.id == selectedID }
    guard matching.count == 1, var profile = matching.first else { return .selectionRequired }
    guard !RestoreSafetyHoldState.load(from: defaults).isProfileHeld(profile.id),
      profile.password.isEmpty
    else { return .unavailable }
    profile.password = try credentialStore.loadPassword(for: profile.id) ?? ""
    return .selected(profile)
  }

  enum ReadOnlyProfiles {
    case empty
    case unavailable
    case loaded(profiles: [ServerProfile], activeID: UUID?)
  }

  // Snapshot stored profiles and credentials without migrating plaintext or finishing edits.
  func readOnlyProfiles(authorizedIDs: Set<UUID>? = nil) throws -> ReadOnlyProfiles {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let defaults = defaultsBox.defaults
    let pending = [Self.pendingReplacementKey, Self.membershipKey, Self.pendingEditKey]
    guard pending.allSatisfy({ defaults.object(forKey: $0) == nil }) else {
      return .unavailable
    }
    let stored = try loadPersistedProfilesStrict()
    guard !stored.isEmpty else { return .empty }
    let holdState = RestoreSafetyHoldState.load(from: defaults)
    let scoped = stored.filter { profile in
      if let authorizedIDs, !authorizedIDs.contains(profile.id) { return false }
      return true
    }
    guard !scoped.isEmpty else { return .empty }
    var hydrated: [ServerProfile] = []
    hydrated.reserveCapacity(scoped.count)
    for var profile in scoped {
      guard !holdState.isProfileHeld(profile.id), profile.password.isEmpty else {
        return .unavailable
      }
      profile.password = try credentialStore.loadPassword(for: profile.id) ?? ""
      hydrated.append(profile)
    }
    let selectedID = selectedProfileID()
    let activeID: UUID?
    if let selectedID, hydrated.contains(where: { $0.id == selectedID }) {
      activeID = selectedID
    } else if stored.count == 1 {
      activeID = hydrated[0].id
    } else {
      activeID = nil
    }
    return .loaded(profiles: hydrated, activeID: activeID)
  }

  /// Collects stored profile metadata and authorized-profile credentials for redaction.
  func readOnlyRedactionSecrets(authorizedIDs: Set<UUID>) -> [String] {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let stored = try? loadPersistedProfilesStrict() else { return [] }
    var values: [String] = []
    for profile in stored {
      values.append(profile.name)
      values.append(profile.host)
      values.append(profile.displayAddress)
      values.append(profile.id.uuidString.lowercased())
      if !profile.rpcPath.isEmpty && profile.rpcPath != "/" {
        values.append(profile.rpcPath)
      }
      if !profile.username.isEmpty {
        values.append(profile.username)
      }
      if !profile.password.isEmpty {
        values.append(profile.password)
      }
      for endpoint in profile.alternativeEndpoints {
        if !endpoint.label.isEmpty {
          values.append(endpoint.label)
        }
        if !endpoint.host.isEmpty {
          values.append(endpoint.host)
        }
        if !endpoint.displayAddress.isEmpty {
          values.append(endpoint.displayAddress)
        }
        if !endpoint.rpcPath.isEmpty && endpoint.rpcPath != "/" {
          values.append(endpoint.rpcPath)
        }
      }
      for preset in profile.downloadDirPresets where !preset.isEmpty {
        values.append(preset)
      }
      for mapping in profile.remotePathMappings {
        if !mapping.remotePrefix.isEmpty {
          values.append(mapping.remotePrefix)
        }
        if !mapping.localMountPrefix.isEmpty {
          values.append(mapping.localMountPrefix)
        }
      }
      if authorizedIDs.contains(profile.id),
        let storedPassword = try? credentialStore.loadPassword(for: profile.id),
        !storedPassword.isEmpty
      {
        values.append(storedPassword)
      }
    }
    return values
  }

  /// Resolves the active profile and hydrates its credential from secure storage.
  public func resolveActiveProfile() throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let profiles = try loadEffectiveProfilesLocked()
    let activeID = activeProfileID(in: profiles)
    let profile = profiles.first(where: { $0.id == activeID }) ?? profiles[0]
    return try loadingCredentialIfNeeded(for: profile)
  }

  /// Resolves a specific profile by ID and hydrates its credential from secure storage.
  public func resolveProfile(id: UUID) throws -> ServerProfile {
    try resolveProfile(id: id, allowDefaultFallback: true)
  }

  func resolveProfile(id: UUID, allowDefaultFallback: Bool) throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let profiles =
      allowDefaultFallback
      ? try loadEffectiveProfilesLocked()
      : try loadPersistedProfilesStrict()
    guard let matched = profiles.first(where: { $0.id == id }) else {
      throw PurePTStoreError.profileNotFound(id.uuidString)
    }
    return try loadingCredentialIfNeeded(for: matched)
  }

  /// Resolves a profile by UUID, exact name, or unambiguous substring without mutating selection.
  public func resolveProfile(matching query: String?) throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !trimmed.isEmpty else {
      return try resolveActiveProfile()
    }

    let profiles = try loadEffectiveProfilesLocked()
    let matched = try findProfile(matchingQuery: trimmed, in: profiles, allowUUID: true)
    return try loadingCredentialIfNeeded(for: matched)
  }

  /// Selects a stored profile by UUID and persists the selection.
  public func selectProfile(id: UUID, fallbackName: String? = nil) throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let profiles = try loadEffectiveProfilesLocked()
    guard let matched = profiles.first(where: { $0.id == id }) else {
      throw PurePTStoreError.profileNotFound(fallbackName ?? id.uuidString)
    }
    setSelectedProfileID(matched.id)
    return matched
  }

  /// Selects a stored profile by exact or unambiguous substring match and persists the selection.
  public func selectProfile(named rawName: String) throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw PurePTStoreError.profileNotFound(rawName)
    }
    let profiles = try loadEffectiveProfilesLocked()
    let matched = try findProfile(matchingQuery: trimmed, in: profiles, allowUUID: false)
    setSelectedProfileID(matched.id)
    return matched
  }

  private func loadEffectiveProfilesLocked() throws -> [ServerProfile] {
    let persisted = try loadPersistedProfilesStrict()
    return persisted.isEmpty ? [.defaultLocal] : persisted
  }

  private func findProfile(
    matchingQuery trimmed: String,
    in profiles: [ServerProfile],
    allowUUID: Bool
  ) throws -> ServerProfile {
    if allowUUID, let uuid = UUID(uuidString: trimmed) {
      guard let matched = profiles.first(where: { $0.id == uuid }) else {
        throw PurePTStoreError.profileNotFound(trimmed)
      }
      return matched
    }

    let exactMatches = profiles.filter {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
        .caseInsensitiveCompare(trimmed) == .orderedSame
    }
    if exactMatches.count == 1 {
      return exactMatches[0]
    }
    if exactMatches.count > 1 {
      throw PurePTStoreError.ambiguousProfileName(
        name: trimmed,
        matches: exactMatches.map(\.name)
      )
    }

    let substringMatches = profiles.filter {
      $0.name.localizedCaseInsensitiveContains(trimmed)
        || $0.displayAddress.localizedCaseInsensitiveContains(trimmed)
    }
    if substringMatches.count == 1 {
      return substringMatches[0]
    }
    if substringMatches.count > 1 {
      throw PurePTStoreError.ambiguousProfileName(
        name: trimmed,
        matches: substringMatches.map(\.name)
      )
    }

    throw PurePTStoreError.profileNotFound(trimmed)
  }

  /// Returns stored profiles matching `query` ordered by exact, prefix, and substring match.
  public func matchingProfiles(query: String) -> [ServerProfile] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let profiles = loadStoredProfiles()
    guard !trimmed.isEmpty else {
      return profiles
    }

    let loweredQuery = trimmed.lowercased()
    var exactMatches: [ServerProfile] = []
    var prefixMatches: [ServerProfile] = []
    var substringMatches: [ServerProfile] = []

    for profile in profiles {
      let normalizedName = profile.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if normalizedName == loweredQuery {
        exactMatches.append(profile)
      } else if normalizedName.hasPrefix(loweredQuery) {
        prefixMatches.append(profile)
      } else if profile.name.localizedCaseInsensitiveContains(trimmed)
        || profile.displayAddress.localizedCaseInsensitiveContains(trimmed)
      {
        substringMatches.append(profile)
      }
    }

    return exactMatches + prefixMatches + substringMatches
  }

  /// Returns whether PT Safe Mode is enabled (defaults to `true`, fail-closed).
  public func isPTSafeModeEnabled() -> Bool {
    defaultsBox.defaults.object(forKey: AppPersistenceKeys.ptSafeModeEnabled) as? Bool ?? true
  }

  /// Returns whether PT Safe Mode has been explicitly persisted in `UserDefaults`.
  func hasPersistedPTSafeMode() -> Bool {
    defaultsBox.defaults.object(forKey: AppPersistenceKeys.ptSafeModeEnabled) != nil
  }

  /// Persists the PT Safe Mode preference.
  public func setPTSafeModeEnabled(_ enabled: Bool) {
    defaultsBox.defaults.set(enabled, forKey: AppPersistenceKeys.ptSafeModeEnabled)
  }

  /// Result of strictly inspecting persisted profiles without migrating or substituting defaults.
  public enum PersistedProfilesInspection: Equatable, Sendable {
    /// No server profiles are stored in `UserDefaults`.
    case empty
    /// Persisted profiles decoded cleanly; reports whether legacy plaintext passwords existed.
    case loaded([ServerProfile], hasLegacyPlaintextPasswords: Bool)
  }

  /// Inspects persisted server profiles read-only without mutating defaults or Keychain.
  ///
  /// Throws `PurePTStoreError.decodingFailed` when stored JSON is corrupt or incomplete.
  public func inspectPersistedProfilesReadOnly() throws -> PersistedProfilesInspection {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let raw = defaultsBox.defaults.object(forKey: AppPersistenceKeys.profiles) else {
      return .empty
    }
    guard let data = raw as? Data else {
      throw PurePTStoreError.decodingFailed("Invalid profiles data.")
    }
    let decoded: [ServerProfile]
    do {
      decoded = try JSONDecoder().decode([ServerProfile].self, from: data)
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    let hasLegacyPasswords =
      Self.containsLegacyPasswordKey(in: data) || decoded.contains { !$0.password.isEmpty }
    let scrubbed = decoded.map { profile -> ServerProfile in
      var copy = profile
      copy.password = ""
      return copy
    }
    if scrubbed.isEmpty {
      return .empty
    }
    return .loaded(scrubbed, hasLegacyPlaintextPasswords: hasLegacyPasswords)
  }

  /// Inspects persisted Hit & Run policy read-only, throwing on corrupt JSON.
  public func inspectHitAndRunPolicyReadOnly() throws -> HitAndRunPolicy? {
    guard let raw = defaultsBox.defaults.object(forKey: AppPersistenceKeys.hitAndRunPolicy) else {
      return nil
    }
    guard let data = raw as? Data else {
      throw PurePTStoreError.decodingFailed("Invalid hitAndRunPolicy data.")
    }
    do {
      return try JSONDecoder().decode(HitAndRunPolicy.self, from: data)
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  /// Loads the persisted Hit & Run policy or returns defaults when absent or corrupt.
  public func loadHitAndRunPolicy() -> HitAndRunPolicy {
    guard let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.hitAndRunPolicy),
      let decoded = try? JSONDecoder().decode(HitAndRunPolicy.self, from: data)
    else {
      return HitAndRunPolicy()
    }
    return decoded
  }

  /// Persists the Hit & Run policy to `UserDefaults`.
  public func saveHitAndRunPolicy(_ policy: HitAndRunPolicy) throws {
    let data: Data
    do {
      data = try JSONEncoder().encode(policy)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.hitAndRunPolicy)
  }

  /// Loads persisted tracker profiles, returning an empty array when absent or corrupt.
  public func loadTrackerProfiles() -> [TrackerProfile] {
    do {
      return try loadTrackerProfilesStrict() ?? []
    } catch {
      let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      let redacted = SensitiveTextRedactor.redactSensitiveText(rawDetail)
      Self.logger.error("Failed to decode stored tracker profiles: \(redacted, privacy: .public)")
      return []
    }
  }

  // Check stored identities and ownership independently of current server availability.
  private static func validateStoredTrackerProfiles(_ profiles: [TrackerProfile]) throws {
    var ids = Set<UUID>()
    var rules = Set<TrackerHostRule>()
    for profile in profiles {
      guard ids.insert(profile.id).inserted else {
        throw TrackerProfileValidationError.duplicateProfileID
      }
      guard !profile.displayName.isEmpty else {
        throw TrackerProfileValidationError.emptyDisplayName
      }
      guard !profile.hostRules.isEmpty else { throw TrackerProfileValidationError.noHostRules }
      for rule in profile.hostRules {
        guard rule.isValid, rules.insert(rule).inserted else {
          throw CocoaError(.fileReadCorruptFile)
        }
      }
    }
  }

  /// Strictly loads persisted tracker profiles, returning `nil` when absent.
  ///
  /// Throws `PurePTStoreError.decodingFailed` when stored JSON is corrupt.
  public func loadTrackerProfilesStrict() throws -> [TrackerProfile]? {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let value = defaultsBox.defaults.object(forKey: AppPersistenceKeys.trackerProfiles) else {
      return nil
    }
    guard let data = value as? Data else {
      throw PurePTStoreError.decodingFailed(CocoaError(.fileReadCorruptFile).localizedDescription)
    }
    do {
      let profiles = try JSONDecoder().decode([TrackerProfile].self, from: data)
      try Self.validateStoredTrackerProfiles(profiles)
      return profiles
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  /// Persists tracker profiles to `UserDefaults`.
  public func saveTrackerProfiles(_ profiles: [TrackerProfile]) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    // A lenient read may have returned an empty list for unreadable data.
    _ = try loadTrackerProfilesStrict()
    let data: Data
    do {
      try Self.validateStoredTrackerProfiles(profiles)
      data = try JSONEncoder().encode(profiles)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.trackerProfiles)
  }

  /// Preserves an unreadable `trackerProfiles` value and installs a validated replacement.
  ///
  /// Throws when the stored value is absent or already readable so ordinary writes remain strict.
  public func replaceUnreadableTrackerProfiles(with profiles: [TrackerProfile]) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let raw = defaultsBox.defaults.object(forKey: AppPersistenceKeys.trackerProfiles) else {
      throw PurePTStoreError.encodingFailed(
        L10n.string("Tracker profiles are not unreadable; use ordinary save instead.")
      )
    }
    do {
      _ = try loadTrackerProfilesStrict()
      throw PurePTStoreError.encodingFailed(
        L10n.string("Tracker profiles are not unreadable; use ordinary save instead.")
      )
    } catch PurePTStoreError.decodingFailed {
      // Expected for unreadable data or wrong-type preferences.
    }
    let data: Data
    do {
      try Self.validateStoredTrackerProfiles(profiles)
      data = try JSONEncoder().encode(profiles)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    // Preserve the exact original raw bytes or wrong-type value before replacing the live key.
    defaultsBox.defaults.set(raw, forKey: AppPersistenceKeys.trackerProfilesUnreadableBackup)
    defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.trackerProfiles)
  }

  func rawTrackerProfilesObject() -> Any? {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    return defaultsBox.defaults.object(forKey: AppPersistenceKeys.trackerProfiles)
  }

  /// Loads the persisted UI language mode.
  public func loadLanguageMode() -> AppLanguageMode {
    AppLanguageMode.loadPersisted(from: defaultsBox.defaults)
  }

  /// Persists the selected UI language mode.
  public func setLanguageMode(_ mode: AppLanguageMode) {
    defaultsBox.defaults.set(mode.rawValue, forKey: AppPersistenceKeys.languageMode)
  }

  /// Loads the persisted appearance mode raw value, if one has been saved.
  public func loadAppearanceModeRawValue() -> String? {
    defaultsBox.defaults.string(forKey: AppPersistenceKeys.appearanceMode)
  }

  /// Persists the selected appearance mode raw value.
  public func setAppearanceModeRawValue(_ rawValue: String) {
    defaultsBox.defaults.set(rawValue, forKey: AppPersistenceKeys.appearanceMode)
  }

  /// The explicit Free choice is distinct from the last server used while on Pro.
  public var mobileFreeProfileID: UUID? {
    get {
      defaultsBox.defaults.string(forKey: AppPersistenceKeys.mobileFreeProfileID)
        .flatMap(UUID.init(uuidString:))
    }
    nonmutating set {
      if let newValue {
        defaultsBox.defaults.set(
          newValue.uuidString, forKey: AppPersistenceKeys.mobileFreeProfileID)
      } else {
        defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.mobileFreeProfileID)
      }
    }
  }

  /// Loads the persisted credential-free Mobile Pro entitlement snapshot, if available.
  public func loadMobileProEntitlementSnapshot() -> MobileProEntitlementSnapshot? {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard
      let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
    else {
      return nil
    }
    return try? JSONDecoder().decode(MobileProEntitlementSnapshot.self, from: data)
  }

  /// Persists the credential-free Mobile Pro entitlement snapshot.
  public func saveMobileProEntitlementSnapshot(_ snapshot: MobileProEntitlementSnapshot) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    let data: Data
    do {
      data = try JSONEncoder().encode(snapshot)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
  }

  /// Removes any persisted Mobile Pro entitlement snapshot.
  public func clearMobileProEntitlementSnapshot() {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    defaultsBox.defaults.removeObject(forKey: AppPersistenceKeys.mobileProEntitlementSnapshot)
  }

  /// Completes interrupted server edits, then updates only the profile's directory presets.
  public func updateProfileDirectoryPresets(
    id: UUID,
    transform: ([String]) throws -> [String]
  ) throws -> ServerProfile {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    try recoverMembershipChange()
    try recoverPendingEdit()
    var profiles = try loadPersistedProfilesStrict()
    guard let index = profiles.firstIndex(where: { $0.id == id }) else {
      throw PurePTStoreError.profileNotFound(id.uuidString)
    }
    let updatedPresets = try transform(profiles[index].downloadDirPresets)
    let pendingMigrationIDs = migrateOrPreserveLegacyPasswords(in: profiles)
    profiles[index].downloadDirPresets = updatedPresets
    try saveProfiles(profiles, pendingMigrationIDs: pendingMigrationIDs)
    return profiles[index]
  }

  /// Strictly loads persisted mobile auto-category rules, throwing on corrupt stored data.
  public func loadMobileAutoCategoryRulesStrict() throws -> [MobileAutoCategoryRule]? {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let raw = defaultsBox.defaults.object(forKey: AppPersistenceKeys.mobileAutoCategoryRules)
    else {
      return nil
    }
    guard let data = raw as? Data else {
      throw PurePTStoreError.decodingFailed(
        L10n.string("Saved auto-category rules could not be read.")
      )
    }
    do {
      return try JSONDecoder().decode([MobileAutoCategoryRule].self, from: data)
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  /// Loads persisted mobile auto-category rules, returning an empty list if absent or unreadable.
  public func loadMobileAutoCategoryRules() -> [MobileAutoCategoryRule] {
    do {
      return try loadMobileAutoCategoryRulesStrict() ?? []
    } catch {
      let redacted = SensitiveTextRedactor.redactSensitiveText(
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      )
      Self.logger.error(
        "Failed to decode mobile auto-category rules: \(redacted, privacy: .public)")
      return []
    }
  }

  /// Persists mobile auto-category rules while failing closed if existing storage is corrupt.
  public func saveMobileAutoCategoryRules(_ rules: [MobileAutoCategoryRule]) throws {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    _ = try loadMobileAutoCategoryRulesStrict()
    for rule in rules {
      try rule.validate()
    }
    let data: Data
    do {
      data = try JSONEncoder().encode(rules)
    } catch {
      throw PurePTStoreError.encodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
    defaultsBox.defaults.set(data, forKey: AppPersistenceKeys.mobileAutoCategoryRules)
  }

  /// Publish only a revision read alongside the password that belongs to this profile.
  public func shareServerRecord(for server: SavedServerState) -> MobileShareServerRecord {
    let profile = server.profile
    var revision: UUID?
    if server.hasStoredPassword, let keychain = credentialStore as? KeychainCredentialStore,
      let item = try? keychain.shareCredential(for: profile.id),
      item.password.utf8.elementsEqual(profile.password.utf8)
    {
      revision = item.revision
    }
    return MobileShareServerRecord(
      from: profile, hasStoredPassword: server.hasStoredPassword, credentialRevision: revision)
  }

  /// Best-effort migration of stored credentials into the shared Keychain access group.
  public func migrateStoredCredentialsToSharedAccessGroupIfNeeded(for profileIDs: [UUID]) {
    guard let keychainStore = credentialStore as? KeychainCredentialStore else {
      return
    }
    for profileID in profileIDs {
      _ = keychainStore.migratePasswordToSharedAccessGroupIfNeeded(for: profileID)
    }
  }

  /// Loads all persisted server profiles strictly, throwing if the stored JSON is corrupt.
  public func loadStoredProfilesStrict() throws -> [ServerProfile] {
    try loadPersistedProfilesStrict()
  }

  private func loadPersistedProfilesStrict() throws -> [ServerProfile] {
    Self.persistenceLock.lock()
    defer { Self.persistenceLock.unlock() }
    guard let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.profiles) else {
      return []
    }
    do {
      return try JSONDecoder().decode([ServerProfile].self, from: data)
    } catch {
      throw PurePTStoreError.decodingFailed(
        SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      )
    }
  }

  private func loadingCredentialIfNeeded(for profile: ServerProfile) throws -> ServerProfile {
    var resolved = profile
    if resolved.password.isEmpty {
      do {
        if let storedPassword = try credentialStore.loadPassword(for: resolved.id) {
          resolved.password = storedPassword
        }
      } catch {
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        throw PurePTStoreError.credentialLoadFailed(
          profileName: resolved.name,
          detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
        )
      }
    }
    return resolved
  }

  private static func containsLegacyPasswordKey(in data: Data) -> Bool {
    guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      return false
    }
    return raw.contains { $0["password"] != nil }
  }
}
