import AppIntents
import Foundation

/// Shared `UserDefaults` persistence keys accessed by both `AppState` and headless Shortcuts.
enum AppPersistenceKeys: Sendable {
  static let profiles = "PurePT.serverProfiles"
  static let selectedProfileID = "PurePT.selectedProfileID"
  static let ptSafeModeEnabled = "PurePT.ptSafeModeEnabled"
  static let hitAndRunPolicy = "PurePT.hitAndRunPolicy"
}

/// Errors surfaced by PurePT App Intents, with passkeys and credentials strictly redacted.
enum PurePTIntentError: Error, CustomLocalizedStringResourceConvertible, LocalizedError, Equatable,
  Sendable
{
  case noServerProfiles
  case profileNotFound(String)
  case ambiguousProfileName(name: String, matches: [String])
  case credentialLoadFailed(profileName: String, detail: String)
  case rpcFailed(profileName: String, detail: String)

  static func sanitizedCredentialFailure(profileName: String, error: Error) -> PurePTIntentError {
    let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return .credentialLoadFailed(
      profileName: profileName,
      detail: NotificationEventTracker.redactSensitiveText(rawDetail)
    )
  }

  static func sanitizedRPCFailure(profileName: String, error: Error) -> PurePTIntentError {
    let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return .rpcFailed(
      profileName: profileName,
      detail: NotificationEventTracker.redactSensitiveText(rawDetail)
    )
  }

  func localizedMessage(locale: String? = nil) -> String {
    switch self {
    case .noServerProfiles:
      return L10n.string("No server profiles are configured in PurePT.", locale: locale)
    case .profileNotFound(let query):
      return L10n.format(
        "Could not find a server profile matching \"%@\".",
        locale: locale,
        query
      )
    case .ambiguousProfileName(let name, let matches):
      return L10n.format(
        "Multiple server profiles match \"%@\": %@.",
        locale: locale,
        name,
        matches.joined(separator: ", ")
      )
    case .credentialLoadFailed(let profileName, let detail):
      let redacted = NotificationEventTracker.redactSensitiveText(detail)
      return L10n.format(
        "Could not load Keychain credentials for %@: %@",
        locale: locale,
        profileName,
        redacted
      )
    case .rpcFailed(let profileName, let detail):
      let redacted = NotificationEventTracker.redactSensitiveText(detail)
      return L10n.format(
        "Could not reach %@: %@",
        locale: locale,
        profileName,
        redacted
      )
    }
  }

  var errorDescription: String? {
    localizedMessage()
  }

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .noServerProfiles:
      return LocalizedStringResource("No server profiles are configured in PurePT.")
    case .profileNotFound(let query):
      return LocalizedStringResource("Could not find a server profile matching \"\(query)\".")
    case .ambiguousProfileName(let name, let matches):
      let list = matches.joined(separator: ", ")
      return LocalizedStringResource("Multiple server profiles match \"\(name)\": \(list).")
    case .credentialLoadFailed(let profileName, let detail):
      let redacted = NotificationEventTracker.redactSensitiveText(detail)
      return LocalizedStringResource(
        "Could not load Keychain credentials for \(profileName): \(redacted)"
      )
    case .rpcFailed(let profileName, let detail):
      let redacted = NotificationEventTracker.redactSensitiveText(detail)
      return LocalizedStringResource("Could not reach \(profileName): \(redacted)")
    }
  }
}

/// Thread-safe `Sendable` wrapper for `UserDefaults` (documented thread-safe by Apple).
final class UserDefaultsBox: @unchecked Sendable {
  let defaults: UserDefaults

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
  }
}

/// Reads and updates persisted server profiles, active selection, and H&R policy without GUI state.
struct PurePTIntentProfileStore: Sendable {
  private let defaultsBox: UserDefaultsBox
  private let credentialStore: any CredentialStoring

  init(
    userDefaults: UserDefaults = .standard,
    credentialStore: any CredentialStoring = KeychainCredentialStore()
  ) {
    self.defaultsBox = UserDefaultsBox(userDefaults)
    self.credentialStore = credentialStore
  }

  func loadStoredProfiles() -> [ServerProfile] {
    guard let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.profiles),
      let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data),
      !decoded.isEmpty
    else {
      return [.defaultLocal]
    }
    return decoded
  }

  func activeProfileID(in profiles: [ServerProfile]) -> UUID {
    let savedID =
      defaultsBox.defaults.string(forKey: AppPersistenceKeys.selectedProfileID)
      .flatMap(UUID.init(uuidString:))
    if let savedID, profiles.contains(where: { $0.id == savedID }) {
      return savedID
    }
    return profiles.first?.id ?? ServerProfile.defaultLocal.id
  }

  func resolveActiveProfile() throws -> ServerProfile {
    let profiles = loadStoredProfiles()
    guard !profiles.isEmpty else {
      throw PurePTIntentError.noServerProfiles
    }
    let activeID = activeProfileID(in: profiles)
    var profile = profiles.first(where: { $0.id == activeID }) ?? profiles[0]

    if profile.password.isEmpty {
      do {
        if let storedPassword = try credentialStore.loadPassword(for: profile.id) {
          profile.password = storedPassword
        }
      } catch {
        throw PurePTIntentError.sanitizedCredentialFailure(
          profileName: profile.name,
          error: error
        )
      }
    }
    return profile
  }

  func selectProfile(id: UUID, fallbackName: String? = nil) throws -> ServerProfile {
    let profiles = loadStoredProfiles()
    guard !profiles.isEmpty else {
      throw PurePTIntentError.noServerProfiles
    }
    guard let matched = profiles.first(where: { $0.id == id }) else {
      throw PurePTIntentError.profileNotFound(fallbackName ?? id.uuidString)
    }
    defaultsBox.defaults.set(matched.id.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
    return matched
  }

  func selectProfile(named rawName: String) throws -> ServerProfile {
    let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw PurePTIntentError.profileNotFound(rawName)
    }
    let profiles = loadStoredProfiles()
    guard !profiles.isEmpty else {
      throw PurePTIntentError.noServerProfiles
    }

    let exactMatches = profiles.filter {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
        .caseInsensitiveCompare(trimmed) == .orderedSame
    }
    if exactMatches.count == 1 {
      let matched = exactMatches[0]
      defaultsBox.defaults.set(matched.id.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
      return matched
    }
    if exactMatches.count > 1 {
      throw PurePTIntentError.ambiguousProfileName(
        name: trimmed,
        matches: exactMatches.map(\.name)
      )
    }

    let substringMatches = profiles.filter {
      $0.name.localizedCaseInsensitiveContains(trimmed)
        || $0.displayAddress.localizedCaseInsensitiveContains(trimmed)
    }
    if substringMatches.count == 1 {
      let matched = substringMatches[0]
      defaultsBox.defaults.set(matched.id.uuidString, forKey: AppPersistenceKeys.selectedProfileID)
      return matched
    }
    if substringMatches.count > 1 {
      throw PurePTIntentError.ambiguousProfileName(
        name: trimmed,
        matches: substringMatches.map(\.name)
      )
    }

    throw PurePTIntentError.profileNotFound(trimmed)
  }

  func loadHitAndRunPolicy() -> HitAndRunPolicy {
    guard let data = defaultsBox.defaults.data(forKey: AppPersistenceKeys.hitAndRunPolicy),
      let decoded = try? JSONDecoder().decode(HitAndRunPolicy.self, from: data)
    else {
      return HitAndRunPolicy()
    }
    return decoded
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
    let byID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
    return identifiers.compactMap { id in
      byID[id].map { makeEntity(from: $0, activeProfileID: activeID) }
    }
  }

  func serverProfileEntities(matching query: String) -> [ServerProfileEntity] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let profiles = loadStoredProfiles()
    let activeID = activeProfileID(in: profiles)
    guard !trimmed.isEmpty else {
      return profiles.map { makeEntity(from: $0, activeProfileID: activeID) }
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

    return (exactMatches + prefixMatches + substringMatches).map {
      makeEntity(from: $0, activeProfileID: activeID)
    }
  }

  func makeEntity(from profile: ServerProfile, activeProfileID: UUID) -> ServerProfileEntity {
    ServerProfileEntity(
      id: profile.id,
      name: profile.name,
      address: profile.displayAddress,
      isLocal: profile.isLocal,
      isActive: profile.id == activeProfileID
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

  func syncSessionConfig(_ config: SessionConfig, forProfileID profileID: UUID) {
    guard let appState, appState.selectedProfileID == profileID else { return }
    appState.applyExternalSessionConfig(config)
  }

  func syncTorrentsChanged(forProfileID profileID: UUID) {
    guard let appState, appState.selectedProfileID == profileID else { return }
    appState.refreshNow()
  }

  func syncSelectedProfile(_ profileID: UUID) {
    guard let appState, appState.selectedProfileID != profileID else { return }
    appState.selectProfile(profileID)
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
  let transportFactory: @Sendable () -> any RPCTransport
  let locale: String?
  let onSessionConfigUpdated: (@Sendable (SessionConfig, UUID) async -> Void)?
  let onTorrentsChanged: (@Sendable (UUID) async -> Void)?
  let onProfileSelected: (@Sendable (UUID) async -> Void)?

  init(
    profileStore: PurePTIntentProfileStore = PurePTIntentProfileStore(),
    transportFactory: @escaping @Sendable () -> any RPCTransport = {
      TransmissionRPCClient.defaultSession
    },
    locale: String? = nil,
    onSessionConfigUpdated: (@Sendable (SessionConfig, UUID) async -> Void)? = nil,
    onTorrentsChanged: (@Sendable (UUID) async -> Void)? = nil,
    onProfileSelected: (@Sendable (UUID) async -> Void)? = nil
  ) {
    self.profileStore = profileStore
    self.transportFactory = transportFactory
    self.locale = locale
    self.onSessionConfigUpdated = onSessionConfigUpdated
    self.onTorrentsChanged = onTorrentsChanged
    self.onProfileSelected = onProfileSelected
  }

  func setTurtleMode(_ action: TurtleModeAction) async throws -> TurtleModeIntentOutcome {
    let profile = try profileStore.resolveActiveProfile()
    let client = makeClient(for: profile)

    let verified = try await performRPC(for: profile) {
      let targetEnabled: Bool
      switch action {
      case .enable:
        targetEnabled = true
      case .disable:
        targetEnabled = false
      case .toggle:
        let current = try await client.getSession()
        targetEnabled = !current.altSpeedEnabled
      }

      // Preserve PT Safe Mode invariant: never modify DHT/PEX/LPD flags during Turtle Mode edits.
      let update = SessionUpdate(altSpeedEnabled: targetEnabled)
      try await client.setSession(update)
      return try await client.getSession()
    }

    await onSessionConfigUpdated?(verified, profile.id)

    let dialogText: String
    if verified.altSpeedEnabled {
      let down = Formatters.speedLimitKBps(verified.altSpeedDown)
      let up = Formatters.speedLimitKBps(verified.altSpeedUp)
      dialogText = L10n.format(
        "Turtle Mode enabled on %@ (↓ %@ · ↑ %@).",
        locale: locale,
        profile.name,
        down,
        up
      )
    } else {
      dialogText = L10n.format("Turtle Mode disabled on %@.", locale: locale, profile.name)
    }

    return TurtleModeIntentOutcome(
      isEnabled: verified.altSpeedEnabled,
      altSpeedDownKBps: verified.altSpeedDown,
      altSpeedUpKBps: verified.altSpeedUp,
      serverName: profile.name,
      dialogText: dialogText
    )
  }

  func pauseAllTorrents(
    skipHitAndRunProtected: Bool = false
  ) async throws -> PauseAllIntentOutcome {
    let profile = try profileStore.resolveActiveProfile()
    let client = makeClient(for: profile)

    guard skipHitAndRunProtected else {
      try await performRPC(for: profile) {
        try await client.stopTorrents(ids: nil)
      }
      await onTorrentsChanged?(profile.id)
      let dialogText = L10n.format("Paused all torrents on %@.", locale: locale, profile.name)
      return PauseAllIntentOutcome(
        pausedCount: nil,
        skippedProtectedOnly: false,
        serverName: profile.name,
        dialogText: dialogText
      )
    }

    let policy = profileStore.loadHitAndRunPolicy()
    let torrents = try await performRPC(for: profile) {
      try await client.getTorrents()
    }

    let activeTorrents = torrents.filter { !$0.status.isPaused }
    let nonProtectedIDs =
      activeTorrents
      .filter { !policy.evaluate(for: $0).isProtected }
      .map(\.id)

    guard !nonProtectedIDs.isEmpty else {
      let skippedProtectedOnly = !activeTorrents.isEmpty
      let dialogText: String
      if skippedProtectedOnly {
        dialogText = L10n.format(
          "All active torrents on %@ are H&R protected; nothing was paused.",
          locale: locale,
          profile.name
        )
      } else {
        dialogText = L10n.format("No active torrents to pause on %@.", locale: locale, profile.name)
      }
      return PauseAllIntentOutcome(
        pausedCount: 0,
        skippedProtectedOnly: skippedProtectedOnly,
        serverName: profile.name,
        dialogText: dialogText
      )
    }

    try await performRPC(for: profile) {
      try await client.stopTorrents(ids: nonProtectedIDs)
    }
    await onTorrentsChanged?(profile.id)

    let key =
      nonProtectedIDs.count == 1
      ? "Paused %lld non-H&R torrent on %@."
      : "Paused %lld non-H&R torrents on %@."
    let dialogText = L10n.format(key, locale: locale, nonProtectedIDs.count, profile.name)
    return PauseAllIntentOutcome(
      pausedCount: nonProtectedIDs.count,
      skippedProtectedOnly: false,
      serverName: profile.name,
      dialogText: dialogText
    )
  }

  func resumeAllTorrents() async throws -> ResumeAllIntentOutcome {
    let profile = try profileStore.resolveActiveProfile()
    let client = makeClient(for: profile)

    try await performRPC(for: profile) {
      try await client.startTorrents(ids: nil)
    }
    await onTorrentsChanged?(profile.id)

    let dialogText = L10n.format("Resumed all torrents on %@.", locale: locale, profile.name)
    return ResumeAllIntentOutcome(serverName: profile.name, dialogText: dialogText)
  }

  func getTransferStatus() async throws -> TransferStatusIntentOutcome {
    let profile = try profileStore.resolveActiveProfile()
    let client = makeClient(for: profile)

    // Sequential RPC calls ensure HTTP 409 session-ID negotiation runs once instead of racing.
    let (config, stats) = try await performRPC(for: profile) {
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
      ptSafeStatus = L10n.string("PT Safe", locale: locale)
    } else {
      let unsafeList = config.unsafeProtocols.joined(separator: ", ")
      ptSafeStatus = L10n.format("Unsafe (%@)", locale: locale, unsafeList)
    }

    let turtleStatus =
      config.altSpeedEnabled
      ? L10n.string("Turtle Mode On", locale: locale)
      : L10n.string("Turtle Mode Off", locale: locale)

    let summary = L10n.format(
      "%@: ↑ %@, ↓ %@ · %lld active, %lld paused · %@ · %@",
      locale: locale,
      profile.name,
      upSpeed,
      downSpeed,
      activeCount,
      pausedCount,
      ptSafeStatus,
      turtleStatus
    )

    let entity = TransferStatusEntity(
      id: "transfer-status-\(profile.id.uuidString)",
      serverName: profile.name,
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
    let dialogText = L10n.format(
      "Switched PurePT server to %@ (%@).",
      locale: locale,
      selected.name,
      selected.displayAddress
    )
    return SwitchProfileIntentOutcome(entity: entity, dialogText: dialogText)
  }

  func switchServerProfile(named name: String) async throws -> SwitchProfileIntentOutcome {
    let selected = try profileStore.selectProfile(named: name)
    await onProfileSelected?(selected.id)
    let entity = profileStore.makeEntity(from: selected, activeProfileID: selected.id)
    let dialogText = L10n.format(
      "Switched PurePT server to %@ (%@).",
      locale: locale,
      selected.name,
      selected.displayAddress
    )
    return SwitchProfileIntentOutcome(entity: entity, dialogText: dialogText)
  }

  private func makeClient(for profile: ServerProfile) -> TransmissionRPCClient {
    TransmissionRPCClient(profile: profile, transport: transportFactory())
  }

  private func performRPC<T>(
    for profile: ServerProfile,
    operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await operation()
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
      transportFactory: { TransmissionRPCClient.defaultSession },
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
      }
    )
  }
}
