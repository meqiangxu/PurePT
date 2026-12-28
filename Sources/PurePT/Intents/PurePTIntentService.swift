import AppIntents
import Foundation
import PurePTCore

/// Errors surfaced by PurePT App Intents, with passkeys and credentials strictly redacted.
enum PurePTIntentError: Error, CustomLocalizedStringResourceConvertible, LocalizedError, Equatable,
  Sendable
{
  case noServerProfiles
  case profileNotFound(String)
  case ambiguousProfileName(name: String, matches: [String])
  case credentialLoadFailed(profileName: String, detail: String)
  case credentialSaveFailed(profileName: String, detail: String)
  case persistenceFailed(String)
  case rpcFailed(profileName: String, detail: String)
  case ptSafeModeBlocked(profileName: String, unsafeProtocols: [String])
  case invalidTurtleModeLimits

  static func sanitizedCredentialFailure(profileName: String, error: Error) -> PurePTIntentError {
    let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return .credentialLoadFailed(
      profileName: SensitiveTextRedactor.redactSensitiveText(profileName),
      detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
    )
  }

  static func sanitizedRPCFailure(profileName: String, error: Error) -> PurePTIntentError {
    let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return .rpcFailed(
      profileName: SensitiveTextRedactor.redactSensitiveText(profileName),
      detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
    )
  }

  func localizedMessage(locale: String? = nil) -> String {
    switch self {
    case .noServerProfiles:
      return L10n.string("No server profiles are configured in PurePT.", locale: locale)
    case .profileNotFound(let query):
      let redactedQuery = SensitiveTextRedactor.redactSensitiveText(query)
      return L10n.format(
        "Could not find a server profile matching \"%@\".",
        locale: locale,
        redactedQuery
      )
    case .ambiguousProfileName(let name, let matches):
      let redactedName = SensitiveTextRedactor.redactSensitiveText(name)
      let redactedMatches = matches.map { SensitiveTextRedactor.redactSensitiveText($0) }
      return L10n.format(
        "Multiple server profiles match \"%@\": %@.",
        locale: locale,
        redactedName,
        redactedMatches.joined(separator: ", ")
      )
    case .credentialLoadFailed(let profileName, let detail):
      let redactedProfile = SensitiveTextRedactor.redactSensitiveText(profileName)
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      return L10n.format(
        "Could not load Keychain credentials for %@: %@",
        locale: locale,
        redactedProfile,
        redacted
      )
    case .credentialSaveFailed(let profileName, let detail):
      let redactedProfile = SensitiveTextRedactor.redactSensitiveText(profileName)
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      return L10n.format(
        "Could not save Keychain credentials for %@: %@",
        locale: locale,
        redactedProfile,
        redacted
      )
    case .persistenceFailed(let detail):
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      return L10n.format("Could not update stored settings: %@", locale: locale, redacted)
    case .rpcFailed(let profileName, let detail):
      let redactedProfile = SensitiveTextRedactor.redactSensitiveText(profileName)
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      return L10n.format(
        "Could not reach %@: %@",
        locale: locale,
        redactedProfile,
        redacted
      )
    case .ptSafeModeBlocked(let profileName, let unsafeProtocols):
      let redactedProfile = SensitiveTextRedactor.redactSensitiveText(profileName)
      let protocols =
        unsafeProtocols.isEmpty ? "DHT, PEX, LPD" : unsafeProtocols.joined(separator: ", ")
      return L10n.format(
        "Blocked resuming torrents on %@ because PT Safe Mode could not disable %@.",
        locale: locale,
        redactedProfile,
        protocols
      )
    case .invalidTurtleModeLimits:
      return L10n.string(
        "Set Turtle Mode download and upload caps to at least 1 KB/s before enabling.",
        locale: locale
      )
    }
  }

  var errorDescription: String? {
    localizedMessage()
  }

  func localizedStringResource(
    locale: String? = nil,
    userDefaults: UserDefaults = .standard
  ) -> LocalizedStringResource {
    let effectiveLocale =
      locale
      ?? L10n.languageMode.localeIdentifier
      ?? AppLanguageMode.loadPersisted(from: userDefaults).localeIdentifier
    let message = localizedMessage(locale: effectiveLocale)
    var resource = LocalizedStringResource("\(message)")
    resource.locale = L10n.locale(for: effectiveLocale ?? L10n.currentLocale)
    return resource
  }

  var localizedStringResource: LocalizedStringResource {
    localizedStringResource(locale: nil)
  }
}

/// Reads and updates persisted server profiles, active selection, and H&R policy via `PurePTStore`.
struct PurePTIntentProfileStore: Sendable {
  private let store: PurePTStore

  init(
    userDefaults: UserDefaults = .standard,
    credentialStore: any CredentialStoring = KeychainCredentialStore()
  ) {
    self.store = PurePTStore(userDefaults: userDefaults, credentialStore: credentialStore)
  }

  func loadStoredProfiles() -> [ServerProfile] {
    store.loadStoredProfiles()
  }

  func activeProfileID(in profiles: [ServerProfile]) -> UUID {
    store.activeProfileID(in: profiles)
  }

  func isHeld(_ id: UUID) -> Bool {
    RestoreSafetyHoldState.load(from: store.userDefaultsBox.defaults).isProfileHeld(id)
  }

  func resolveActiveProfile() throws -> ServerProfile {
    do {
      return try store.resolveActiveProfile()
    } catch {
      throw mapStoreError(error)
    }
  }

  func resolveProfile(id: UUID) throws -> ServerProfile {
    do {
      return try store.resolveProfile(id: id)
    } catch {
      throw mapStoreError(error)
    }
  }

  func hasStoredProfile(id: UUID) -> Bool {
    store.hasStoredProfile(id: id)
  }

  func isPTSafeModeEnabled() -> Bool {
    store.isPTSafeModeEnabled()
  }

  func persistedLanguageMode() -> AppLanguageMode {
    store.loadLanguageMode()
  }

  func selectProfile(id: UUID, fallbackName: String? = nil) throws -> ServerProfile {
    do {
      return try store.selectProfile(id: id, fallbackName: fallbackName)
    } catch {
      throw mapStoreError(error, profileNameFallback: fallbackName ?? id.uuidString)
    }
  }

  func selectProfile(named rawName: String) throws -> ServerProfile {
    do {
      return try store.selectProfile(named: rawName)
    } catch {
      throw mapStoreError(error, profileNameFallback: rawName)
    }
  }

  func loadHitAndRunPolicy() -> HitAndRunPolicy {
    store.loadHitAndRunPolicy()
  }

  func loadTrackerProfilesStrict() throws -> [TrackerProfile]? {
    try store.loadTrackerProfilesStrict()
  }

  func allServerProfileEntities() -> [ServerProfileEntity] {
    let profiles = loadStoredProfiles()
    let activeID = activeProfileID(in: profiles)
    return profiles.map { makeEntity(from: $0, activeProfileID: activeID) }
  }

  func serverProfileEntities(for identifiers: [UUID]) -> [ServerProfileEntity] {
    guard !identifiers.isEmpty else { return [] }
    let profiles = loadStoredProfiles()
    let activeID = activeProfileID(in: profiles)
    let byID = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return identifiers.compactMap { id in
      byID[id].map { makeEntity(from: $0, activeProfileID: activeID) }
    }
  }

  func serverProfileEntities(matching query: String) -> [ServerProfileEntity] {
    let profiles = loadStoredProfiles()
    let activeID = activeProfileID(in: profiles)
    return store.matchingProfiles(query: query).map {
      makeEntity(from: $0, activeProfileID: activeID)
    }
  }

  func makeEntity(from profile: ServerProfile, activeProfileID: UUID) -> ServerProfileEntity {
    ServerProfileEntity(
      id: profile.id,
      name: SensitiveTextRedactor.redactSensitiveText(profile.name),
      address: SensitiveTextRedactor.redactSensitiveText(profile.displayAddress),
      isLocal: profile.isLocal,
      isActive: profile.id == activeProfileID
    )
  }

  private func mapStoreError(
    _ error: Error,
    profileNameFallback: String = ""
  ) -> PurePTIntentError {
    if let storeError = error as? PurePTStoreError {
      switch storeError {
      case .noServerProfiles:
        return .noServerProfiles
      case .profileNotFound(let query):
        return .profileNotFound(query)
      case .ambiguousProfileName(let name, let matches):
        return .ambiguousProfileName(name: name, matches: matches)
      case .credentialLoadFailed(let profileName, let detail):
        return .credentialLoadFailed(profileName: profileName, detail: detail)
      case .credentialSaveFailed(let profileName, let detail):
        return .credentialSaveFailed(profileName: profileName, detail: detail)
      case .credentialDeleteFailed(_, let detail):
        return .persistenceFailed(storeError.errorDescription ?? detail)
      case .decodingFailed(let detail), .encodingFailed(let detail):
        return .persistenceFailed(detail)
      }
    }
    return PurePTIntentError.sanitizedCredentialFailure(
      profileName: profileNameFallback,
      error: error
    )
  }
}

/// Bridges headless App Intent updates back into a live `AppState` when the GUI is running.
@MainActor
final class PurePTIntentLiveBridge {
  static let shared = PurePTIntentLiveBridge()

  private weak var appState: AppState?

  private init() {}

  func register(_ appState: AppState) {
    self.appState = appState
  }

  func unregister(_ appState: AppState) {
    if self.appState === appState {
      self.appState = nil
    }
  }

  private var activeInteractiveAppState: AppState? {
    guard let appState, appState.isInteractiveSessionActive, !appState.isOnboardingPresented else {
      return nil
    }
    return appState
  }

  func syncSessionConfig(_ config: SessionConfig, forProfileID profileID: UUID) {
    guard let appState = activeInteractiveAppState, appState.selectedProfileID == profileID else {
      return
    }
    appState.applyExternalSessionConfig(config)
  }

  func syncTorrentsChanged(forProfileID profileID: UUID) {
    guard let appState = activeInteractiveAppState, appState.selectedProfileID == profileID else {
      return
    }
    appState.refreshNow()
  }

  func syncSelectedProfile(_ profileID: UUID) {
    guard let appState = activeInteractiveAppState, appState.selectedProfileID != profileID else {
      return
    }
    appState.selectProfile(profileID)
  }

  func liveProfile(id: UUID?) -> ServerProfile? {
    guard let appState = activeInteractiveAppState else { return nil }
    let targetProfile: ServerProfile
    if let id {
      guard let matched = appState.profiles.first(where: { $0.id == id }) else {
        return nil
      }
      targetProfile = matched
    } else {
      targetProfile = appState.selectedProfile
    }
    guard !appState.failedCredentialLoadIDs.contains(targetProfile.id) else {
      return nil
    }
    return targetProfile
  }

  func liveClient(forProfileID profileID: UUID) -> (any TorrentBackend)? {
    guard let appState = activeInteractiveAppState, appState.selectedProfileID == profileID else {
      return nil
    }
    return appState.liveRPCClientForIntents
  }

  func livePTSafeModeEnabled() -> Bool? {
    activeInteractiveAppState?.ptSafeModeEnabled
  }

  func liveProfileIDs() -> Set<UUID>? {
    guard let appState = activeInteractiveAppState else { return nil }
    return Set(appState.profiles.map(\.id))
  }
}

struct TurtleModeIntentOutcome: Equatable, Sendable {
  let isEnabled: Bool
  let altSpeedDownKBps: Int
  let altSpeedUpKBps: Int
  let serverName: String
  let dialogText: String
}

struct PauseAllIntentOutcome: Equatable, Sendable {
  let pausedCount: Int?
  let skippedProtectedOnly: Bool
  let serverName: String
  let dialogText: String
}

struct ResumeAllIntentOutcome: Equatable, Sendable {
  let serverName: String
  let dialogText: String
}

struct TransferStatusIntentOutcome: Sendable {
  let entity: TransferStatusEntity
  let dialogText: String
}

struct SwitchProfileIntentOutcome: Sendable {
  let entity: ServerProfileEntity
  let dialogText: String
}

/// Headless-safe business logic powering PurePT's App Intents and Shortcuts.
struct PurePTIntentService: Sendable {
  let profileStore: PurePTIntentProfileStore
  let transportFactory: (@Sendable () -> any RPCTransport)?
  let locale: String?
  let onSessionConfigUpdated: (@Sendable (SessionConfig, UUID) async -> Void)?
  let onTorrentsChanged: (@Sendable (UUID) async -> Void)?
  let onProfileSelected: (@Sendable (UUID) async -> Void)?
  let liveProfileProvider: (@Sendable (UUID?) async -> ServerProfile?)?
  let liveClientProvider: (@Sendable (UUID) async -> (any TorrentBackend)?)?
  let livePTSafeModeProvider: (@Sendable () async -> Bool?)?
  let liveProfileIDsProvider: (@Sendable () async -> Set<UUID>?)?

  init(
    profileStore: PurePTIntentProfileStore = PurePTIntentProfileStore(),
    transportFactory: (@Sendable () -> any RPCTransport)? = nil,
    locale: String? = nil,
    onSessionConfigUpdated: (@Sendable (SessionConfig, UUID) async -> Void)? = nil,
    onTorrentsChanged: (@Sendable (UUID) async -> Void)? = nil,
    onProfileSelected: (@Sendable (UUID) async -> Void)? = nil,
    liveProfileProvider: (@Sendable (UUID?) async -> ServerProfile?)? = nil,
    liveClientProvider: (@Sendable (UUID) async -> (any TorrentBackend)?)? = nil,
    livePTSafeModeProvider: (@Sendable () async -> Bool?)? = nil,
    liveProfileIDsProvider: (@Sendable () async -> Set<UUID>?)? = nil
  ) {
    self.profileStore = profileStore
    self.transportFactory = transportFactory
    self.locale = locale
    self.onSessionConfigUpdated = onSessionConfigUpdated
    self.onTorrentsChanged = onTorrentsChanged
    self.onProfileSelected = onProfileSelected
    self.liveProfileProvider = liveProfileProvider
    self.liveClientProvider = liveClientProvider
    self.livePTSafeModeProvider = livePTSafeModeProvider
    self.liveProfileIDsProvider = liveProfileIDsProvider
  }

  private var resolvedLocale: String? {
    locale
      ?? L10n.languageMode.localeIdentifier
      ?? profileStore.persistedLanguageMode().localeIdentifier
  }

  func setTurtleMode(_ action: TurtleModeAction) async throws -> TurtleModeIntentOutcome {
    let profile = try await resolveProfile()
    let resolved = await resolveClient(for: profile)
    let client = resolved.client

    let verified = try await performRPC(for: profile, using: resolved) {
      let mappedAction: AutomationTurtleAction
      switch action {
      case .enable: mappedAction = .enable
      case .disable: mappedAction = .disable
      case .toggle: mappedAction = .toggle
      }
      do {
        return try await DaemonSafetyOperations.applyTurtleMode(
          action: mappedAction,
          using: client,
          skipInitialFetchOnDisable: true
        )
      } catch DaemonSafetyOperations.TurtleModeError.invalidLimits {
        throw PurePTIntentError.invalidTurtleModeLimits
      }
    }

    await onSessionConfigUpdated?(verified, profile.id)

    let activeLocale = resolvedLocale
    let redactedServerName = SensitiveTextRedactor.redactSensitiveText(profile.name)
    let dialogText: String
    if verified.altSpeedEnabled {
      let down = Formatters.speedLimitKBps(verified.altSpeedDown)
      let up = Formatters.speedLimitKBps(verified.altSpeedUp)
      dialogText = L10n.format(
        "Turtle Mode enabled on %@ (↓ %@ · ↑ %@).",
        locale: activeLocale,
        redactedServerName,
        down,
        up
      )
    } else {
      dialogText = L10n.format(
        "Turtle Mode disabled on %@.",
        locale: activeLocale,
        redactedServerName
      )
    }

    return TurtleModeIntentOutcome(
      isEnabled: verified.altSpeedEnabled,
      altSpeedDownKBps: verified.altSpeedDown,
      altSpeedUpKBps: verified.altSpeedUp,
      serverName: redactedServerName,
      dialogText: dialogText
    )
  }

  func pauseAllTorrents(
    skipHitAndRunProtected: Bool = true
  ) async throws -> PauseAllIntentOutcome {
    let profile = try await resolveProfile()
    let resolved = await resolveClient(for: profile)
    let client = resolved.client
    let activeLocale = resolvedLocale
    let redactedServerName = SensitiveTextRedactor.redactSensitiveText(profile.name)
    let policy = profileStore.loadHitAndRunPolicy()
    let shouldSpareProtected =
      policy.isEnabled && (skipHitAndRunProtected || !policy.allowExternalPauseOfProtected)

    guard shouldSpareProtected else {
      try await performRPC(for: profile, using: resolved) {
        try await client.stopTorrents(ids: nil)
      }
      await onTorrentsChanged?(profile.id)
      let dialogText = L10n.format(
        "Paused all torrents on %@.",
        locale: activeLocale,
        redactedServerName
      )
      return PauseAllIntentOutcome(
        pausedCount: nil,
        skippedProtectedOnly: false,
        serverName: redactedServerName,
        dialogText: dialogText
      )
    }

    // Reject unreadable settings before contacting the daemon. Recheck after the
    // fetch because the user can edit both rules and links while it is in flight.
    _ = try profileStore.loadTrackerProfilesStrict()
    let outcome = try await performRPC(for: profile, using: resolved) {
      var torrents = try await client.getTorrents()
      var trackerProfiles = try profileStore.loadTrackerProfilesStrict() ?? []
      if client.engineKind == .qbittorrent,
        trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID != nil })
      {
        torrents = try await DaemonSafetyOperations.loadTargetsWithTrackers(
          torrents, using: client
        )
        trackerProfiles = try profileStore.loadTrackerProfilesStrict() ?? []
      }
      let partition = DaemonSafetyOperations.partitionForPause(
        targets: torrents,
        policy: profileStore.loadHitAndRunPolicy(),
        includeProtected: false,
        trackerProfiles: trackerProfiles
      )
      let nonProtectedIDs = partition.pausable.map(\.id)

      guard !nonProtectedIDs.isEmpty else {
        let skippedProtectedOnly = !partition.blockedProtected.isEmpty
        let dialogText: String
        if skippedProtectedOnly {
          dialogText = L10n.format(
            "All active torrents on %@ are H&R protected; nothing was paused.",
            locale: activeLocale,
            redactedServerName
          )
        } else {
          dialogText = L10n.format(
            "No active torrents to pause on %@.",
            locale: activeLocale,
            redactedServerName
          )
        }
        return PauseAllIntentOutcome(
          pausedCount: 0,
          skippedProtectedOnly: skippedProtectedOnly,
          serverName: redactedServerName,
          dialogText: dialogText
        )
      }

      try await client.stopTorrents(ids: nonProtectedIDs)
      let key =
        nonProtectedIDs.count == 1
        ? "Paused %lld non-H&R torrent on %@."
        : "Paused %lld non-H&R torrents on %@."
      let dialogText = L10n.format(
        key,
        locale: activeLocale,
        nonProtectedIDs.count,
        redactedServerName
      )
      return PauseAllIntentOutcome(
        pausedCount: nonProtectedIDs.count,
        skippedProtectedOnly: false,
        serverName: redactedServerName,
        dialogText: dialogText
      )
    }

    if let pausedCount = outcome.pausedCount, pausedCount > 0 {
      await onTorrentsChanged?(profile.id)
    }
    return outcome
  }

  func resumeAllTorrents() async throws -> ResumeAllIntentOutcome {
    let profile = try await resolveProfile()
    let resolved = await resolveClient(for: profile)
    let client = resolved.client
    let ptSafeEnabled = await resolvePTSafeModeEnabled()

    if ptSafeEnabled {
      let verifiedConfig = try await performRPC(for: profile, using: resolved) {
        try await DaemonSafetyOperations.verifyOrEnforcePTSafeMode(using: client)
      }

      await onSessionConfigUpdated?(verifiedConfig, profile.id)

      guard verifiedConfig.isPTSafe else {
        throw PurePTIntentError.ptSafeModeBlocked(
          profileName: SensitiveTextRedactor.redactSensitiveText(profile.name),
          unsafeProtocols: verifiedConfig.unsafeProtocols
        )
      }
    }

    try await performRPC(for: profile, using: resolved) {
      try await client.startTorrents(ids: nil)
    }
    await onTorrentsChanged?(profile.id)

    let redactedServerName = SensitiveTextRedactor.redactSensitiveText(profile.name)
    let dialogText = L10n.format(
      "Resumed all torrents on %@.",
      locale: resolvedLocale,
      redactedServerName
    )
    return ResumeAllIntentOutcome(serverName: redactedServerName, dialogText: dialogText)
  }

  func getTransferStatus(
    forProfileID profileID: UUID? = nil
  ) async throws -> TransferStatusIntentOutcome {
    let profile = try await resolveProfile(id: profileID)
    let resolved = await resolveClient(for: profile)
    let client = resolved.client
    let activeLocale = resolvedLocale

    // Sequential RPC calls ensure HTTP 409 session-ID negotiation runs once instead of racing.
    let (config, stats) = try await performRPC(for: profile, using: resolved) {
      let fetchedConfig = try await client.getSession()
      let fetchedStats = try await client.getSessionStats()
      return (fetchedConfig, fetchedStats)
    }

    await onSessionConfigUpdated?(config, profile.id)

    let upSpeed = Formatters.speed(stats.uploadSpeed)
    let downSpeed = Formatters.speed(stats.downloadSpeed)
    let upBytes = Int(clamping: max(0, stats.uploadSpeed))
    let downBytes = Int(clamping: max(0, stats.downloadSpeed))
    let activeCount = max(0, stats.activeTorrentCount)
    let pausedCount = max(0, stats.pausedTorrentCount)
    let totalCount = max(0, stats.torrentCount)
    let isPTSafe = config.isPTSafe

    let ptSafeStatus: String
    if isPTSafe {
      ptSafeStatus = L10n.string("PT Safe", locale: activeLocale)
    } else {
      let unsafeList = config.unsafeProtocols.joined(separator: ", ")
      ptSafeStatus = L10n.format("Unsafe (%@)", locale: activeLocale, unsafeList)
    }

    let turtleStatus =
      config.altSpeedEnabled
      ? L10n.string("Turtle Mode On", locale: activeLocale)
      : L10n.string("Turtle Mode Off", locale: activeLocale)

    let redactedServerName = SensitiveTextRedactor.redactSensitiveText(profile.name)
    let summary = L10n.format(
      "%@: ↑ %@, ↓ %@ · %lld active, %lld paused · %@ · %@",
      locale: activeLocale,
      redactedServerName,
      upSpeed,
      downSpeed,
      activeCount,
      pausedCount,
      ptSafeStatus,
      turtleStatus
    )

    let entity = TransferStatusEntity(
      id: TransferStatusEntity.identifier(for: profile.id),
      serverName: redactedServerName,
      uploadSpeed: upSpeed,
      downloadSpeed: downSpeed,
      uploadSpeedBytesPerSecond: upBytes,
      downloadSpeedBytesPerSecond: downBytes,
      activeTorrentCount: activeCount,
      pausedTorrentCount: pausedCount,
      totalTorrentCount: totalCount,
      isPTSafe: isPTSafe,
      ptSafeStatus: ptSafeStatus,
      isTurtleModeEnabled: config.altSpeedEnabled,
      summary: summary
    )
    return TransferStatusIntentOutcome(entity: entity, dialogText: summary)
  }

  func transferStatusEntities(for identifiers: [String]) async throws -> [TransferStatusEntity] {
    guard !identifiers.isEmpty else { return [] }
    let liveIDs = await liveProfileIDsProvider?() ?? []
    var seenProfileIDs: Set<UUID> = []
    var entities: [TransferStatusEntity] = []

    for identifier in identifiers {
      guard let profileID = TransferStatusEntity.profileID(from: identifier) else { continue }
      guard seenProfileIDs.insert(profileID).inserted else { continue }
      var knownLive = liveIDs.contains(profileID)
      if !knownLive {
        knownLive = await liveProfileProvider?(profileID) != nil
      }
      guard knownLive || profileStore.hasStoredProfile(id: profileID) else { continue }
      let outcome = try await getTransferStatus(forProfileID: profileID)
      entities.append(outcome.entity)
    }

    return entities
  }

  func allServerProfileEntities() -> [ServerProfileEntity] {
    profileStore.allServerProfileEntities()
  }

  func serverProfileEntities(for identifiers: [UUID]) -> [ServerProfileEntity] {
    profileStore.serverProfileEntities(for: identifiers)
  }

  func serverProfileEntities(matching query: String) -> [ServerProfileEntity] {
    profileStore.serverProfileEntities(matching: query)
  }

  func switchServerProfile(
    id: UUID,
    fallbackName: String? = nil
  ) async throws -> SwitchProfileIntentOutcome {
    let selected = try profileStore.selectProfile(id: id, fallbackName: fallbackName)
    await onProfileSelected?(selected.id)
    let entity = profileStore.makeEntity(from: selected, activeProfileID: selected.id)
    let redactedName = SensitiveTextRedactor.redactSensitiveText(selected.name)
    let redactedAddress = SensitiveTextRedactor.redactSensitiveText(selected.displayAddress)
    let dialogText = L10n.format(
      "Switched PurePT server to %@ (%@).",
      locale: resolvedLocale,
      redactedName,
      redactedAddress
    )
    return SwitchProfileIntentOutcome(entity: entity, dialogText: dialogText)
  }

  func switchServerProfile(named name: String) async throws -> SwitchProfileIntentOutcome {
    let selected = try profileStore.selectProfile(named: name)
    await onProfileSelected?(selected.id)
    let entity = profileStore.makeEntity(from: selected, activeProfileID: selected.id)
    let redactedName = SensitiveTextRedactor.redactSensitiveText(selected.name)
    let redactedAddress = SensitiveTextRedactor.redactSensitiveText(selected.displayAddress)
    let dialogText = L10n.format(
      "Switched PurePT server to %@ (%@).",
      locale: resolvedLocale,
      redactedName,
      redactedAddress
    )
    return SwitchProfileIntentOutcome(entity: entity, dialogText: dialogText)
  }

  private func resolveProfile(id: UUID? = nil) async throws -> ServerProfile {
    let profile: ServerProfile
    if let liveProfile = await liveProfileProvider?(id) {
      profile = liveProfile
    } else if let id {
      profile = try profileStore.resolveProfile(id: id)
    } else {
      profile = try profileStore.resolveActiveProfile()
    }
    guard !profileStore.isHeld(profile.id) else {
      throw PurePTIntentError.persistenceFailed(
        L10n.string("Paused after restore. Review connection settings before reconnecting."))
    }
    return profile
  }

  private struct ResolvedBackend: Sendable {
    let client: any TorrentBackend
    let binding: BackendProfileBinding?

    func run<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
      guard let binding else {
        return try await operation()
      }
      return try await BackendProfileBinding.withBinding(binding, operation: operation)
    }
  }

  private func resolveClient(for profile: ServerProfile) async -> ResolvedBackend {
    if let liveClient = await liveClientProvider?(profile.id),
      liveClient.engineKind == profile.engine
    {
      let snapshot = await liveClient.profileSnapshot
      if snapshot.profile == profile {
        let binding = BackendProfileBinding(
          backendID: UInt(bitPattern: ObjectIdentifier(liveClient)),
          expectedProfileID: profile.id,
          expectedEpoch: snapshot.epoch
        )
        return ResolvedBackend(client: liveClient, binding: binding)
      }
    }
    return ResolvedBackend(client: makeClient(for: profile), binding: nil)
  }

  private func resolvePTSafeModeEnabled() async -> Bool {
    if let liveValue = await livePTSafeModeProvider?() {
      return liveValue
    }
    return profileStore.isPTSafeModeEnabled()
  }

  private func makeClient(for profile: ServerProfile) -> any TorrentBackend {
    TorrentBackendFactory.makeBackend(profile: profile, transport: transportFactory?())
  }

  private func performRPC<T: Sendable>(
    for profile: ServerProfile,
    using resolved: ResolvedBackend,
    operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await resolved.run(operation)
    } catch let error as PurePTIntentError {
      throw error
    } catch {
      throw PurePTIntentError.sanitizedRPCFailure(profileName: profile.name, error: error)
    }
  }
}

/// Task-local runtime container allowing parallel unit tests to inject isolated services.
enum PurePTIntentRuntime: Sendable {
  @TaskLocal static var current: PurePTIntentService?

  static func resolvedService() -> PurePTIntentService {
    current ?? makeLiveService()
  }

  static func makeLiveService() -> PurePTIntentService {
    PurePTIntentService(
      profileStore: PurePTIntentProfileStore(),
      transportFactory: nil,
      locale: nil,
      onSessionConfigUpdated: { config, profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncSessionConfig(config, forProfileID: profileID)
        }
      },
      onTorrentsChanged: { profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncTorrentsChanged(forProfileID: profileID)
        }
      },
      onProfileSelected: { profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.syncSelectedProfile(profileID)
        }
      },
      liveProfileProvider: { id in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.liveProfile(id: id)
        }
      },
      liveClientProvider: { profileID in
        await MainActor.run {
          PurePTIntentLiveBridge.shared.liveClient(forProfileID: profileID)
        }
      },
      livePTSafeModeProvider: {
        await MainActor.run {
          PurePTIntentLiveBridge.shared.livePTSafeModeEnabled()
        }
      },
      liveProfileIDsProvider: {
        await MainActor.run {
          PurePTIntentLiveBridge.shared.liveProfileIDs()
        }
      }
    )
  }
}
