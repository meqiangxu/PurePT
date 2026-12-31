import Foundation

/// Allowlisted credential-free server metadata mirrored to the iOS/iPadOS Share Extension.
public struct MobileShareServerRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
  /// Stable server profile identifier.
  public let id: UUID
  /// Display name of the saved server.
  public let name: String
  /// Daemon engine kind (`transmission` or `qbittorrent`).
  public let engine: EngineKind
  /// Primary server hostname or IP address.
  public let host: String
  /// Primary server TCP port.
  public let port: Int
  /// Primary RPC/API endpoint path.
  public let rpcPath: String
  /// Preserves percent-encoded RPC paths configured on mobile profiles.
  public let rpcPathIsPercentEncoded: Bool
  /// Whether HTTPS is enabled for the primary endpoint.
  public let useHTTPS: Bool
  /// Optional HTTP Basic Auth or WebUI username (never includes password).
  public let username: String
  /// Ordered alternative endpoints for failover or LAN/VPN switching.
  public let alternativeEndpoints: [ServerEndpoint]
  /// Active alternative endpoint identifier, if one is currently selected.
  public let activeEndpointID: UUID?
  /// Saved remote download directory presets for this server.
  public let downloadDirPresets: [String]
  /// Whether the host app has a stored Keychain password for this server (never the secret).
  public let hasStoredPassword: Bool

  /// Random Keychain write ID independent of the password, absent for legacy items.
  public let credentialRevision: UUID?

  /// Creates a credential-free share record from a full `ServerProfile`.
  public init(
    from profile: ServerProfile, hasStoredPassword: Bool = false, credentialRevision: UUID? = nil
  ) {
    self.credentialRevision = credentialRevision
    self.id = profile.id
    self.name = MobileTorrentImporter.displayText(profile.name, secrets: [profile.password])
    self.engine = profile.engine
    self.host = profile.host
    self.port = profile.port
    self.rpcPath = profile.rpcPath
    self.rpcPathIsPercentEncoded = profile.rpcPathIsPercentEncoded
    self.useHTTPS = profile.useHTTPS
    self.username = profile.username
    self.alternativeEndpoints = profile.alternativeEndpoints.map { endpoint in
      var copy = endpoint
      copy.label = MobileTorrentImporter.displayText(endpoint.label, secrets: [profile.password])
      return copy
    }
    self.activeEndpointID = profile.activeEndpointID
    self.downloadDirPresets = profile.downloadDirPresets.filter {
      MobileTorrentImporter.displayText($0, secrets: []) == $0
    }
    self.hasStoredPassword = hasStoredPassword
  }

  /// Creates a credential-free share record directly from allowlisted metadata fields.
  public init(
    id: UUID,
    name: String,
    engine: EngineKind,
    host: String,
    port: Int,
    rpcPath: String,
    rpcPathIsPercentEncoded: Bool = false,
    useHTTPS: Bool,
    username: String,
    alternativeEndpoints: [ServerEndpoint] = [],
    activeEndpointID: UUID? = nil,
    downloadDirPresets: [String] = [],
    hasStoredPassword: Bool = false
  ) {
    self.credentialRevision = nil
    self.id = id
    self.name = name
    self.engine = engine
    self.host = host
    self.port = port
    self.rpcPath = rpcPath
    self.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    self.useHTTPS = useHTTPS
    self.username = username
    self.alternativeEndpoints = alternativeEndpoints
    self.activeEndpointID = activeEndpointID
    self.downloadDirPresets = downloadDirPresets
    self.hasStoredPassword = hasStoredPassword
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case engine
    case host
    case port
    case rpcPath
    case rpcPathIsPercentEncoded
    case useHTTPS
    case username
    case alternativeEndpoints
    case activeEndpointID
    case downloadDirPresets
    case hasStoredPassword
    case credentialRevision
  }

  /// Decodes a credential-free server record while defaulting missing `hasStoredPassword`.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    engine = try container.decode(EngineKind.self, forKey: .engine)
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(Int.self, forKey: .port)
    rpcPath = try container.decode(String.self, forKey: .rpcPath)
    rpcPathIsPercentEncoded =
      try container.decodeIfPresent(Bool.self, forKey: .rpcPathIsPercentEncoded) ?? false
    useHTTPS = try container.decode(Bool.self, forKey: .useHTTPS)
    username = try container.decode(String.self, forKey: .username)
    alternativeEndpoints =
      try container.decodeIfPresent([ServerEndpoint].self, forKey: .alternativeEndpoints) ?? []
    activeEndpointID = try container.decodeIfPresent(UUID.self, forKey: .activeEndpointID)
    downloadDirPresets =
      try container.decodeIfPresent([String].self, forKey: .downloadDirPresets) ?? []
    credentialRevision = try container.decodeIfPresent(UUID.self, forKey: .credentialRevision)
    hasStoredPassword =
      try container.decodeIfPresent(Bool.self, forKey: .hasStoredPassword) ?? false
  }

  /// Reconstructs a `ServerProfile` hydrated solely with an external Keychain password.
  public func toServerProfile(password: String = "") -> ServerProfile {
    var profile = ServerProfile(
      id: id,
      name: name,
      host: host,
      port: port,
      rpcPath: rpcPath,
      useHTTPS: useHTTPS,
      username: username,
      password: password,
      downloadDirPresets: downloadDirPresets,
      remotePathMappings: [],
      fleetMonitoringEnabled: false,
      engine: engine,
      alternativeEndpoints: alternativeEndpoints,
      activeEndpointID: activeEndpointID
    )
    profile.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    return profile
  }

  /// Strictly redacted RPC/API endpoint string safe for display.
  public var redactedEndpoint: String {
    toServerProfile().redactedRPCEndpoint
  }
}

/// Credential-free host configuration snapshot shared with the Share Extension via App Group.
public struct MobileShareExtensionSharedState: Codable, Equatable, Hashable, Sendable {
  /// Schema version for forward-compatible decoding across host app and extension.
  public static let currentSchemaVersion = 1

  /// Snapshot schema version.
  public let schemaVersion: Int
  /// Timestamp when the host app last wrote this shared state.
  public let updatedAt: Date
  /// Allowlisted credential-free server metadata records.
  public let servers: [MobileShareServerRecord]
  /// Preferred active server profile identifier from the host app.
  public let selectedServerID: UUID?
  /// Fail-closed PT Safe Mode policy flag (defaults to `true` when omitted).
  public let ptSafeModeEnabled: Bool
  /// Local Hit & Run policy used to evaluate import previews.
  public let hitAndRunPolicy: HitAndRunPolicy
  /// Ordered automatic category, label, and directory preset rules.
  public let autoCategoryRules: [MobileAutoCategoryRule]
  /// Active UI language mode selected in the host app.
  public let languageMode: AppLanguageMode
  /// Optional raw appearance mode string (`system`, `light`, or `dark`).
  public let appearanceModeRawValue: String?
  /// True when the host app reported a corrupt or unreadable server store.
  public let isHostStoreUnavailable: Bool

  private enum CodingKeys: String, CodingKey {
    case schemaVersion
    case updatedAt
    case servers
    case selectedServerID
    case ptSafeModeEnabled
    case hitAndRunPolicy
    case autoCategoryRules
    case languageMode
    case appearanceModeRawValue
    case isHostStoreUnavailable
  }

  /// Creates a shared Share Extension state snapshot.
  public init(
    schemaVersion: Int = currentSchemaVersion,
    updatedAt: Date = Date(),
    servers: [MobileShareServerRecord],
    selectedServerID: UUID?,
    ptSafeModeEnabled: Bool = true,
    hitAndRunPolicy: HitAndRunPolicy = HitAndRunPolicy(),
    autoCategoryRules: [MobileAutoCategoryRule] = [],
    languageMode: AppLanguageMode = .system,
    appearanceModeRawValue: String? = nil,
    isHostStoreUnavailable: Bool = false
  ) {
    self.schemaVersion = schemaVersion
    self.updatedAt = updatedAt
    self.servers = servers
    self.selectedServerID = selectedServerID
    self.ptSafeModeEnabled = ptSafeModeEnabled
    self.hitAndRunPolicy = hitAndRunPolicy
    self.autoCategoryRules = autoCategoryRules
    self.languageMode = languageMode
    self.appearanceModeRawValue = appearanceModeRawValue
    self.isHostStoreUnavailable = isHostStoreUnavailable
  }

  /// Decodes shared state while defaulting missing `ptSafeModeEnabled` to `true` (fail-closed).
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schemaVersion =
      try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
      ?? Self.currentSchemaVersion
    updatedAt =
      try container.decodeIfPresent(Date.self, forKey: .updatedAt)
      ?? Date(timeIntervalSince1970: 0)
    servers =
      try container.decodeIfPresent([MobileShareServerRecord].self, forKey: .servers) ?? []
    selectedServerID = try container.decodeIfPresent(UUID.self, forKey: .selectedServerID)
    ptSafeModeEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .ptSafeModeEnabled) ?? true
    hitAndRunPolicy =
      try container.decodeIfPresent(HitAndRunPolicy.self, forKey: .hitAndRunPolicy)
      ?? HitAndRunPolicy()
    autoCategoryRules =
      try container.decodeIfPresent(
        [MobileAutoCategoryRule].self,
        forKey: .autoCategoryRules
      ) ?? []
    languageMode =
      try container.decodeIfPresent(AppLanguageMode.self, forKey: .languageMode) ?? .system
    appearanceModeRawValue = try container.decodeIfPresent(
      String.self,
      forKey: .appearanceModeRawValue
    )
    isHostStoreUnavailable =
      try container.decodeIfPresent(Bool.self, forKey: .isHostStoreUnavailable) ?? false
  }
}

/// Outcome of reading the shared App Group state snapshot without swallowing corruption.
public enum MobileShareExtensionStateLoadResult: Equatable, Sendable {
  /// No shared state payload has been written yet.
  case missing
  /// Stored payload exists but could not be decoded as valid shared state.
  case corrupt
  /// Valid shared state payload decoded cleanly.
  case loaded(MobileShareExtensionSharedState)
}

/// App Group persistence mirror for credential-free Share Extension configuration.
public struct MobileShareExtensionSharedStateMirror: Sendable {
  private let defaultsBox: UserDefaultsBox?

  /// Creates a mirror backed by the given `UserDefaultsBox`, or a no-op mirror when `nil`.
  public init(defaultsBox: UserDefaultsBox?) {
    self.defaultsBox = defaultsBox
  }

  /// Creates a mirror backed by a shared App Group suite, or `.disabled` if unavailable.
  public static func suite(_ suiteName: String) -> MobileShareExtensionSharedStateMirror {
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      return .disabled
    }
    return MobileShareExtensionSharedStateMirror(
      defaultsBox: UserDefaultsBox(defaults, suiteName: suiteName)
    )
  }

  /// Disabled mirror used when the App Group container is unavailable.
  public static let disabled = MobileShareExtensionSharedStateMirror(defaultsBox: nil)

  /// True when an accessible shared defaults container backs this mirror.
  public var isEnabled: Bool {
    defaultsBox != nil
  }

  /// Loads the shared state while distinguishing missing data from corrupt payloads.
  public func loadStateResult() -> MobileShareExtensionStateLoadResult {
    guard let defaults = defaultsBox?.defaults,
      let raw = defaults.object(forKey: AppPersistenceKeys.mobileShareExtensionState)
    else {
      return .missing
    }
    guard let data = raw as? Data,
      let decoded = try? JSONDecoder().decode(MobileShareExtensionSharedState.self, from: data)
    else {
      return .corrupt
    }
    return .loaded(decoded)
  }

  /// Loads the mirrored credential-free shared state, or `nil` when absent or corrupt.
  public func loadState() -> MobileShareExtensionSharedState? {
    if case .loaded(let state) = loadStateResult() {
      return state
    }
    return nil
  }

  /// Saves the credential-free shared state snapshot to App Group defaults.
  public func saveState(_ state: MobileShareExtensionSharedState) {
    guard let defaults = defaultsBox?.defaults,
      let data = try? JSONEncoder().encode(state)
    else {
      return
    }
    defaults.set(data, forKey: AppPersistenceKeys.mobileShareExtensionState)
  }

  /// Clears any mirrored Share Extension state from App Group defaults.
  public func clearState() {
    defaultsBox?.defaults.removeObject(forKey: AppPersistenceKeys.mobileShareExtensionState)
  }
}

/// Explanation returned when the Share Extension blocks access for non-Pro or revoked users.
public enum MobileShareProGateReason: Equatable, Hashable, Sendable {
  /// User is on the Free tier without an active Mobile Pro purchase.
  case freeTier
  /// Previously unlocked Mobile Pro entitlement was refunded or revoked.
  case revoked(MobileProRevocationRecord?)
  /// Purchase is awaiting external approval (such as Ask to Buy).
  case pendingApproval
  /// StoreKit returned an unverified transaction (fail-closed).
  case verificationFailed(String)

  /// Localized concise title explaining why the Share Extension is locked.
  public var title: String {
    switch self {
    case .freeTier:
      return L10n.string("Share Extension Requires Mobile Pro")
    case .revoked:
      return L10n.string("Mobile Pro Access Revoked")
    case .pendingApproval:
      return L10n.string("Purchase Pending Approval")
    case .verificationFailed:
      return L10n.string("Pro Verification Unavailable")
    }
  }

  /// Localized explanation of the current entitlement status.
  public var explanation: String {
    switch self {
    case .freeTier:
      return L10n.string(
        "Sending .torrent files and magnet links directly from Safari or Files is part of the "
          + "one-time PurePT Mobile Pro purchase."
      )
    case .revoked:
      return L10n.string(
        "Your PurePT Mobile Pro purchase was refunded or revoked. Saved servers and safety "
          + "settings are preserved in PurePT."
      )
    case .pendingApproval:
      return L10n.string(
        "Your PurePT Mobile Pro purchase is waiting for approval. Share Extension access will "
          + "unlock automatically once approved."
      )
    case .verificationFailed(let detail):
      let safe = SafetyRedactor.redactForLog(detail)
      if safe.isEmpty {
        return L10n.string(
          "PurePT could not verify your Mobile Pro transaction. Open PurePT to restore or "
            + "refresh your purchase."
        )
      }
      return L10n.format(
        "PurePT could not verify your Mobile Pro transaction (%@). Open PurePT to restore or "
          + "refresh your purchase.",
        safe
      )
    }
  }

  /// Localized guidance reassuring Free and revoked users that manual import remains free.
  public var manualImportGuidance: String {
    L10n.string(
      "You can still add .torrent files and magnet links manually inside PurePT for free, with "
        + "full PT Safe Mode checks, H&R protection, and passkey redaction."
    )
  }
}

/// Access decision returned by `MobileShareExtensionEntitlementGate`.
public enum MobileShareAccessDecision: Equatable, Sendable {
  /// Share Extension is unlocked by a verified Mobile Pro entitlement.
  case allowed(MobileProUnlockRecord)
  /// Share Extension must stop before loading servers or dispatching network calls.
  case blocked(MobileShareProGateReason)
}

/// Pure entitlement gate ensuring live StoreKit revocations beat stale App Group mirrors.
public enum MobileShareExtensionEntitlementGate: Sendable {
  /// Evaluates Share Extension access from an optional live StoreKit check and App Group mirror.
  public static func evaluate(
    liveResult: MobileProEntitlementCheckResult?,
    mirroredSnapshot: MobileProEntitlementSnapshot?
  ) -> MobileShareAccessDecision {
    if let liveResult {
      switch liveResult {
      case .entitled(let transaction):
        if case .revoked(let refund) = mirroredSnapshot?.status,
          refund.transactionID == transaction.transactionID
        {
          return .blocked(.revoked(refund))
        }
        if transaction.isActiveEntitlement {
          return .allowed(transaction.unlockRecord)
        }
        return .blocked(.revoked(transaction.revocationRecord()))
      case .revoked(let revocation):
        return .blocked(.revoked(revocation))
      case .notEntitled:
        if let mirroredSnapshot, mirroredSnapshot.isPendingApproval {
          return .blocked(.pendingApproval)
        }
        return .blocked(.freeTier)
      case .verificationFailed(let detail):
        return .blocked(.verificationFailed(SafetyRedactor.redactForLog(detail)))
      }
    }

    guard let mirroredSnapshot else {
      return .blocked(.freeTier)
    }
    switch mirroredSnapshot.status {
    case .pro(let unlock):
      return .allowed(unlock)
    case .revoked(let revocation):
      return .blocked(.revoked(revocation))
    case .pendingApproval:
      return .blocked(.pendingApproval)
    case .free:
      return .blocked(.freeTier)
    }
  }
}
