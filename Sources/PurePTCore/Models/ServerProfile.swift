import CryptoKit
import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Maps a remote daemon download directory prefix to a local mounted path.
public struct RemotePathMapping: Codable, Identifiable, Hashable, Sendable {
  /// Stable identifier for this path mapping.
  public var id: UUID
  /// Remote POSIX directory prefix reported by the daemon.
  public var remotePrefix: String
  /// Corresponding local mount directory prefix on macOS.
  public var localMountPrefix: String

  /// Creates a remote-to-local path mapping.
  public init(
    id: UUID = UUID(),
    remotePrefix: String,
    localMountPrefix: String
  ) {
    self.id = id
    self.remotePrefix = remotePrefix
    self.localMountPrefix = localMountPrefix
  }

  /// Returns `true` when both remote and local prefixes normalize cleanly.
  public var isValid: Bool {
    LocalFilePathResolver.normalizePOSIXPath(remotePrefix, expandTilde: false) != nil
      && LocalFilePathResolver.normalizePOSIXPath(localMountPrefix, expandTilde: true) != nil
  }
}

/// Supported BitTorrent daemon RPC/API engines.
public enum EngineKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// Transmission JSON-RPC daemon (`/transmission/rpc`).
  case transmission
  /// qBittorrent WebUI API v2 daemon (`/api/v2`).
  case qbittorrent

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Human-readable engine name for settings and diagnostics.
  public var displayName: String {
    switch self {
    case .transmission:
      return "Transmission"
    case .qbittorrent:
      return "qBittorrent"
    }
  }

  /// Compact badge label for server rows.
  public var shortBadge: String {
    switch self {
    case .transmission:
      return "TR"
    case .qbittorrent:
      return "qB"
    }
  }

  /// Default TCP port for the engine.
  public var defaultPort: Int {
    switch self {
    case .transmission:
      return 9091
    case .qbittorrent:
      return 8080
    }
  }

  /// Default HTTP API path for the engine.
  public var defaultRPCPath: String {
    switch self {
    case .transmission:
      return "/transmission/rpc"
    case .qbittorrent:
      return "/api/v2"
    }
  }

  /// Feature capabilities supported by this engine.
  public var capabilities: BackendCapabilities {
    BackendCapabilities.forEngine(self)
  }
}

/// Feature capability matrix for a BitTorrent daemon engine.
public struct BackendCapabilities: Equatable, Hashable, Sendable {
  /// Whether `setLocation(..., move: false)` can relink metadata without moving files on disk.
  public let supportsLocationChangeWithoutMove: Bool
  /// Whether per-torrent bandwidth priority (`low`/`normal`/`high`) is supported.
  public let supportsTorrentBandwidthPriority: Bool
  /// Whether per-torrent `honorsSessionLimits` is supported.
  public let supportsHonorsSessionLimits: Bool
  /// File download priorities supported by the engine.
  public let supportedFilePriorities: [TorrentFilePriority]
  /// Whether download and seeding queue limits can be toggled independently.
  public let supportsSeparateSeedQueueToggle: Bool
  /// Whether arbitrary multi-day bitmasks are supported for Turtle mode scheduling.
  public let supportsArbitraryTurtleScheduleDays: Bool
  /// Whether the daemon supports reading and disabling DHT.
  public let supportsDHTControl: Bool
  /// Whether the daemon supports reading and disabling PEX.
  public let supportsPEXControl: Bool
  /// Whether the daemon supports reading and disabling LPD/LSD.
  public let supportsLPDControl: Bool
  /// Whether the daemon supports manual tracker reannounce requests.
  public let supportsReannounce: Bool
  /// Whether the daemon supports independent categories with save paths (e.g., qBittorrent).
  public let supportsCategories: Bool

  /// True when the backend supports full PT Safe Mode verification across DHT, PEX, and LPD/LSD.
  public var supportsFullPTSafeModeVerification: Bool {
    supportsDHTControl && supportsPEXControl && supportsLPDControl
  }

  /// Default capabilities for Transmission JSON-RPC daemons.
  public static let transmission = forEngine(.transmission)

  /// Default capabilities for qBittorrent WebUI API v2 daemons.
  public static let qbittorrent = forEngine(.qbittorrent)

  /// Creates a `BackendCapabilities` descriptor.
  public init(
    supportsLocationChangeWithoutMove: Bool = true,
    supportsTorrentBandwidthPriority: Bool,
    supportsHonorsSessionLimits: Bool,
    supportedFilePriorities: [TorrentFilePriority],
    supportsSeparateSeedQueueToggle: Bool,
    supportsArbitraryTurtleScheduleDays: Bool,
    supportsDHTControl: Bool = true,
    supportsPEXControl: Bool = true,
    supportsLPDControl: Bool = true,
    supportsReannounce: Bool = true,
    supportsCategories: Bool = false
  ) {
    self.supportsLocationChangeWithoutMove = supportsLocationChangeWithoutMove
    self.supportsTorrentBandwidthPriority = supportsTorrentBandwidthPriority
    self.supportsHonorsSessionLimits = supportsHonorsSessionLimits
    self.supportedFilePriorities = supportedFilePriorities
    self.supportsSeparateSeedQueueToggle = supportsSeparateSeedQueueToggle
    self.supportsArbitraryTurtleScheduleDays = supportsArbitraryTurtleScheduleDays
    self.supportsDHTControl = supportsDHTControl
    self.supportsPEXControl = supportsPEXControl
    self.supportsLPDControl = supportsLPDControl
    self.supportsReannounce = supportsReannounce
    self.supportsCategories = supportsCategories
  }

  /// Returns the capability descriptor for `engine`.
  public static func forEngine(_ engine: EngineKind) -> BackendCapabilities {
    switch engine {
    case .transmission:
      return BackendCapabilities(
        supportsLocationChangeWithoutMove: true,
        supportsTorrentBandwidthPriority: true,
        supportsHonorsSessionLimits: true,
        supportedFilePriorities: [.low, .normal, .high],
        supportsSeparateSeedQueueToggle: true,
        supportsArbitraryTurtleScheduleDays: true,
        supportsCategories: false
      )
    case .qbittorrent:
      return BackendCapabilities(
        supportsLocationChangeWithoutMove: false,
        supportsTorrentBandwidthPriority: false,
        supportsHonorsSessionLimits: false,
        supportedFilePriorities: [.normal, .high],
        supportsSeparateSeedQueueToggle: false,
        supportsArbitraryTurtleScheduleDays: false,
        supportsCategories: true
      )
    }
  }
}

/// Fixed schedule presets supported by engines without arbitrary day bitmasks (e.g., qBittorrent).
public enum TurtleSchedulePreset: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable
{
  case everyDay
  case weekdays
  case weekends
  case monday
  case tuesday
  case wednesday
  case thursday
  case friday
  case saturday
  case sunday

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Equivalent `AltSpeedScheduleDays` bitmask for this preset.
  public var scheduleDays: AltSpeedScheduleDays {
    switch self {
    case .everyDay: return .everyDay
    case .weekdays: return .weekdays
    case .weekends: return .weekends
    case .monday: return .monday
    case .tuesday: return .tuesday
    case .wednesday: return .wednesday
    case .thursday: return .thursday
    case .friday: return .friday
    case .saturday: return .saturday
    case .sunday: return .sunday
    }
  }

  /// Localization key for displaying this preset in Settings.
  public var localizationKey: String {
    switch self {
    case .everyDay: return "Every Day"
    case .weekdays: return "Weekdays"
    case .weekends: return "Weekends"
    case .monday: return "Monday"
    case .tuesday: return "Tuesday"
    case .wednesday: return "Wednesday"
    case .thursday: return "Thursday"
    case .friday: return "Friday"
    case .saturday: return "Saturday"
    case .sunday: return "Sunday"
    }
  }

  /// Returns the exact or nearest preset for an arbitrary `AltSpeedScheduleDays` bitmask.
  public static func nearest(for days: AltSpeedScheduleDays) -> TurtleSchedulePreset {
    let masked = days.masked
    if let exact = Self.allCases.first(where: { $0.scheduleDays == masked }) {
      return exact
    }
    if masked.isEmpty {
      return .everyDay
    }
    if masked.isSubset(of: .weekends) {
      return .weekends
    }
    if masked.isSubset(of: .weekdays) {
      return .weekdays
    }
    return .everyDay
  }
}

/// Connection configuration and preferences for a BitTorrent daemon server.
public struct ServerProfile: Codable, Identifiable, Hashable, Sendable {
  /// Stable unique identifier for this server profile.
  public var id: UUID
  /// User-facing display name for this server.
  public var name: String
  /// Hostname or IP address of the Transmission RPC endpoint.
  public var host: String
  /// TCP port of the Transmission RPC endpoint.
  public var port: Int
  /// HTTP path to the Transmission RPC endpoint.
  public var rpcPath: String
  // Existing profiles store literal paths, including literal percent characters.
  var rpcPathIsPercentEncoded = false
  /// Whether HTTPS is used for RPC requests.
  public var useHTTPS: Bool
  /// Optional HTTP Basic Auth username.
  public var username: String
  /// Transient HTTP Basic Auth password stored externally in Keychain.
  public var password: String
  /// Preset download directories offered in add/move dialogs.
  public var downloadDirPresets: [String]
  /// Remote-to-local mount path mappings for opening downloaded files.
  public var remotePathMappings: [RemotePathMapping]
  /// Whether background fleet monitoring is enabled for this profile when unselected.
  public var fleetMonitoringEnabled: Bool
  /// Backend daemon engine kind.
  public var engine: EngineKind
  /// Ordered alternative endpoints (LAN, VPN, remote) for this single server.
  public var alternativeEndpoints: [ServerEndpoint]
  /// Currently active endpoint UUID when connected via an alternative address (`nil` = primary).
  public var activeEndpointID: UUID?

  /// Coding keys serialized into persistent profile storage (excluding passwords).
  public enum CodingKeys: String, CodingKey {
    /// Unique profile identifier key.
    case id
    /// Profile display name key.
    case name
    /// Server hostname key.
    case host
    /// Server TCP port key.
    case port
    /// RPC endpoint path key.
    case rpcPath
    /// Set only for paths containing URL escapes in mobile endpoint drafts.
    case rpcPathIsPercentEncoded
    /// HTTPS toggle key.
    case useHTTPS
    /// Basic Auth username key.
    case username
    /// Download directory presets key.
    case downloadDirPresets
    /// Remote path mappings key.
    case remotePathMappings
    /// Opt-in background fleet monitoring key.
    case fleetMonitoringEnabled
    /// Backend engine kind key.
    case engine
    /// Ordered alternative endpoints key.
    case alternativeEndpoints
    /// Active alternative endpoint ID key.
    case activeEndpointID
  }

  private enum LegacyCodingKeys: String, CodingKey {
    case password
  }

  /// Creates a server profile with the supplied connection and path options.
  public init(
    id: UUID = UUID(),
    name: String,
    host: String = "127.0.0.1",
    port: Int = 9091,
    rpcPath: String = "/transmission/rpc",
    useHTTPS: Bool = false,
    username: String = "",
    password: String = "",
    downloadDirPresets: [String] = [],
    remotePathMappings: [RemotePathMapping] = [],
    fleetMonitoringEnabled: Bool = false,
    engine: EngineKind = .transmission,
    alternativeEndpoints: [ServerEndpoint] = [],
    activeEndpointID: UUID? = nil
  ) {
    self.id = id
    self.name = name
    self.host = host
    self.port = port
    self.rpcPath = rpcPath
    self.useHTTPS = useHTTPS
    self.username = username
    self.password = password
    self.downloadDirPresets = downloadDirPresets
    self.remotePathMappings = remotePathMappings
    self.fleetMonitoringEnabled = fleetMonitoringEnabled
    self.engine = engine
    self.alternativeEndpoints = alternativeEndpoints
    self.activeEndpointID = activeEndpointID
  }

  /// Decodes a server profile while preserving legacy plaintext password migration support.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(Int.self, forKey: .port)
    rpcPath = try container.decode(String.self, forKey: .rpcPath)
    rpcPathIsPercentEncoded =
      try container.decodeIfPresent(Bool.self, forKey: .rpcPathIsPercentEncoded) ?? false
    useHTTPS = try container.decode(Bool.self, forKey: .useHTTPS)
    username = try container.decode(String.self, forKey: .username)
    password = try legacyContainer.decodeIfPresent(String.self, forKey: .password) ?? ""
    downloadDirPresets =
      try container.decodeIfPresent([String].self, forKey: .downloadDirPresets) ?? []
    remotePathMappings =
      try container.decodeIfPresent([RemotePathMapping].self, forKey: .remotePathMappings) ?? []
    fleetMonitoringEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .fleetMonitoringEnabled) ?? false
    engine = try container.decodeIfPresent(EngineKind.self, forKey: .engine) ?? .transmission
    alternativeEndpoints =
      try container.decodeIfPresent([ServerEndpoint].self, forKey: .alternativeEndpoints) ?? []
    activeEndpointID = try container.decodeIfPresent(UUID.self, forKey: .activeEndpointID)
  }

  /// Encodes profile metadata without persisting passwords.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    try container.encode(host, forKey: .host)
    try container.encode(port, forKey: .port)
    try container.encode(rpcPath, forKey: .rpcPath)
    if rpcPathIsPercentEncoded {
      try container.encode(true, forKey: .rpcPathIsPercentEncoded)
    }
    try container.encode(useHTTPS, forKey: .useHTTPS)
    try container.encode(username, forKey: .username)
    try container.encode(downloadDirPresets, forKey: .downloadDirPresets)
    try container.encode(remotePathMappings, forKey: .remotePathMappings)
    try container.encode(fleetMonitoringEnabled, forKey: .fleetMonitoringEnabled)
    try container.encode(engine, forKey: .engine)
    if !alternativeEndpoints.isEmpty {
      try container.encode(alternativeEndpoints, forKey: .alternativeEndpoints)
    }
    if let activeEndpointID {
      try container.encode(activeEndpointID, forKey: .activeEndpointID)
    }
  }

  /// Returns `true` when the host refers to loopback (`localhost`, `127.0.0.1`, or `::1`).
  public var isLocal: Bool {
    var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
      normalized = String(normalized.dropFirst().dropLast())
    }
    let lowered = normalized.lowercased()
    if lowered == "127.0.0.1" || lowered == "localhost" {
      return true
    }
    if let ipv6 = Self.parseIPv6Address(normalized) {
      return Self.isLoopbackIPv6(ipv6)
    }
    return false
  }

  /// Returns `true` when the profile targets a local Transmission daemon.
  public var isLocalTransmission: Bool {
    isLocal && engine == .transmission
  }

  /// Feature capabilities for this profile's configured engine.
  public var capabilities: BackendCapabilities {
    engine.capabilities
  }

  /// Formatted `host:port` string, bracketing bare IPv6 literals.
  public var displayAddress: String {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedHost.hasPrefix("[") && !trimmedHost.hasSuffix("]")
      && trimmedHost.contains(":") && Self.parseIPv6Address(trimmedHost) != nil
    {
      return "[\(trimmedHost)]:\(port)"
    }
    return "\(trimmedHost):\(port)"
  }

  /// Resolved Transmission RPC URL, or `nil` when host or port is invalid.
  public var rpcURL: URL? {
    guard let normalizedHost = Self.normalizedHostForURL(host), (1...65535).contains(port) else {
      return nil
    }

    var components = URLComponents()
    components.scheme = useHTTPS ? "https" : "http"
    components.host = normalizedHost
    components.port = port

    let trimmedPath = rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawPath: String
    let rawQuery: String?
    if let querySeparator = trimmedPath.firstIndex(of: "?") {
      rawPath = String(trimmedPath[..<querySeparator])
      let afterQuestion = String(trimmedPath[trimmedPath.index(after: querySeparator)...])
      rawQuery = afterQuestion.isEmpty ? nil : afterQuestion
    } else {
      rawPath = trimmedPath
      rawQuery = nil
    }

    if rawPath.isEmpty {
      components.path = engine.defaultRPCPath
    } else if rpcPathIsPercentEncoded {
      // Validate before assigning percentEncodedPath, whose setter traps on invalid input.
      guard rawPath.hasPrefix("/"),
        let parsed = URLComponents(string: "https://example.invalid" + rawPath),
        parsed.fragment == nil
      else { return nil }
      components.percentEncodedPath = parsed.percentEncodedPath
    } else if rawPath.hasPrefix("/") {
      components.path = rawPath
    } else {
      components.path = "/\(rawPath)"
    }

    if let rawQuery {
      if let queryComponents = URLComponents(string: "http://example.invalid/p?\(rawQuery)"),
        let percentEncodedQuery = queryComponents.percentEncodedQuery
      {
        components.percentEncodedQuery = percentEncodedQuery
      } else {
        components.query = rawQuery
      }
    }

    return components.url
  }

  private static func parseIPv6Address(_ literal: String) -> in6_addr? {
    let addrPart: String
    if let percentIndex = literal.firstIndex(of: "%") {
      let zonePart = literal[literal.index(after: percentIndex)...]
      guard !zonePart.isEmpty, !zonePart.contains(where: \.isWhitespace) else { return nil }
      addrPart = String(literal[..<percentIndex])
    } else {
      addrPart = literal
    }

    guard !addrPart.isEmpty else { return nil }
    var addr = in6_addr()
    let parsed = addrPart.withCString { cString in
      inet_pton(AF_INET6, cString, &addr)
    }
    return parsed == 1 ? addr : nil
  }

  private static func normalizedHostForURL(_ rawHost: String) -> String? {
    let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }

    if trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
      guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 else {
        return nil
      }
      let inner = String(trimmed.dropFirst().dropLast())
      guard !inner.isEmpty, !inner.contains("["), !inner.contains("]"),
        parseIPv6Address(inner) != nil
      else {
        return nil
      }
      return "[\(inner)]"
    }

    if trimmed.contains(":") {
      guard parseIPv6Address(trimmed) != nil else { return nil }
      return "[\(trimmed)]"
    }

    return trimmed
  }

  private static func isLoopbackIPv6(_ addr: in6_addr) -> Bool {
    let bytes = withUnsafeBytes(of: addr) { Array($0) }
    guard bytes.count == 16 else { return false }

    let isExactLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
    if isExactLoopback {
      return true
    }

    let isIPv4MappedLoopback =
      bytes.prefix(10).allSatisfy { $0 == 0 }
      && bytes[10] == 0xff
      && bytes[11] == 0xff
      && bytes[12] == 127
      && bytes[13] == 0
      && bytes[14] == 0
      && bytes[15] == 1
    return isIPv4MappedLoopback
  }

  /// Canonical lowercase endpoint key combining scheme, host, port, and RPC path.
  public var normalizedEndpointKey: String {
    let normalizedHost =
      Self.normalizedHostForURL(host)?.lowercased()
      ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let trimmedPath = rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedPath: String
    if trimmedPath.isEmpty {
      normalizedPath = engine.defaultRPCPath
    } else if trimmedPath.hasPrefix("/") {
      normalizedPath = trimmedPath
    } else {
      normalizedPath = "/\(trimmedPath)"
    }
    let scheme = useHTTPS ? "https" : "http"
    return "\(scheme)://\(normalizedHost):\(port)\(normalizedPath)"
  }

  /// Returns `true` when both profiles target the same engine and canonical RPC endpoint.
  public func matchesEndpoint(of other: ServerProfile) -> Bool {
    engine == other.engine && normalizedEndpointKey == other.normalizedEndpointKey
  }

  // A legacy literal percent and an encoded delimiter can share the same stored path
  // but route to different daemons. Keep comparison and fleet cache identity in sync.
  private var connectionEndpointKey: String {
    rpcPathIsPercentEncoded ? "encoded:\(normalizedEndpointKey)" : normalizedEndpointKey
  }

  /// Returns `true` when both profiles match in engine, endpoint, username, and password.
  public func matchesConnection(of other: ServerProfile) -> Bool {
    // RPC authentication and the fleet token use bytes, unlike Unicode String equality.
    engine == other.engine
      && connectionEndpointKey.utf8.elementsEqual(other.connectionEndpointKey.utf8)
      && username.utf8.elementsEqual(other.username.utf8)
      && password.utf8.elementsEqual(other.password.utf8)
  }

  /// Deterministic SHA-256 token identifying engine, endpoint, and credentials without secrets.
  public var fleetConnectionToken: String {
    var payload = "\(engine.rawValue)\0\(connectionEndpointKey)\0\(username)\0\(password)"
    if !alternativeEndpoints.isEmpty {
      let alternativesSignature = alternativeEndpoints.map { endpoint in
        let flags =
          "\(endpoint.isApproved ? 1 : 0)\(endpoint.isEnabled ? 1 : 0)"
          + "\(endpoint.allowStoredCredentials ? 1 : 0)"
        return "\(endpoint.id.uuidString):\(endpoint.normalizedEndpointKey(for: engine)):\(flags)"
      }.joined(separator: ",")
      payload += "\0\(alternativesSignature)"
    }
    let digest = SHA256.hash(data: Data(payload.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Primary endpoint synthesized deterministically from this profile's single-address fields.
  public var primaryEndpoint: ServerEndpoint {
    ServerEndpoint(
      id: ServerEndpoint.primaryID(for: id),
      label: L10n.string("Primary"),
      host: host,
      port: port,
      rpcPath: rpcPath,
      rpcPathIsPercentEncoded: rpcPathIsPercentEncoded,
      useHTTPS: useHTTPS,
      isApproved: true,
      isEnabled: true,
      allowStoredCredentials: true
    )
  }

  /// Deduplicated, ordered list of endpoints starting with `primaryEndpoint`.
  public var orderedEndpoints: [ServerEndpoint] {
    let primary = primaryEndpoint
    let dedupedAlternatives = ServerEndpointNormalizer.deduplicate(
      alternativeEndpoints,
      engine: engine,
      excludingPrimaryKey: primary.normalizedEndpointKey(for: engine)
    )
    return [primary] + dedupedAlternatives
  }

  /// Currently active endpoint, falling back to `primaryEndpoint` when unset or ineligible.
  public var activeEndpoint: ServerEndpoint {
    guard let activeEndpointID else { return primaryEndpoint }
    if activeEndpointID == primaryEndpoint.id {
      return primaryEndpoint
    }
    if let match = alternativeEndpoints.first(where: {
      $0.id == activeEndpointID && $0.isEnabled && $0.isApproved
    }) {
      return match
    }
    return primaryEndpoint
  }

  /// Display address (`host:port`) of the currently active endpoint.
  public var activeDisplayAddress: String {
    activeEndpoint.displayAddress
  }

  /// Returns `true` when at least one alternative endpoint is configured.
  public var hasAlternativeEndpoints: Bool {
    !alternativeEndpoints.isEmpty
  }

  /// Returns `true` when at least one alternative endpoint is both enabled and approved.
  public var hasApprovedAlternativeEndpoints: Bool {
    alternativeEndpoints.contains { $0.isEnabled && $0.isApproved }
  }

  /// Returns a copy targeting `endpoint`, optionally stripping credentials for another origin.
  public func profile(
    using endpoint: ServerEndpoint,
    includeStoredCredentials: Bool = false
  ) -> ServerProfile {
    let isPrimary = endpoint.id == primaryEndpoint.id
    let sameOrigin = ServerEndpointNormalizer.hasSameOrigin(primaryEndpoint, endpoint)
    let sendCreds = isPrimary || sameOrigin || includeStoredCredentials
    var copy = ServerProfile(
      id: id,
      name: name,
      host: endpoint.host,
      port: endpoint.port,
      rpcPath: endpoint.rpcPath,
      useHTTPS: endpoint.useHTTPS,
      username: sendCreds ? username : "",
      password: sendCreds ? password : "",
      downloadDirPresets: downloadDirPresets,
      remotePathMappings: remotePathMappings,
      fleetMonitoringEnabled: fleetMonitoringEnabled,
      engine: engine,
      alternativeEndpoints: alternativeEndpoints,
      activeEndpointID: isPrimary ? nil : endpoint.id
    )
    copy.rpcPathIsPercentEncoded = endpoint.rpcPathIsPercentEncoded
    return copy
  }

  /// Returns `true` when both profiles share the same configured primary and alternative endpoints.
  public func matchesEndpointConfiguration(of other: ServerProfile) -> Bool {
    matchesConnection(of: other) && alternativeEndpoints == other.alternativeEndpoints
  }

  /// Base64-encoded HTTP Basic Authorization header value when username is non-empty.
  public var basicAuthHeaderValue: String? {
    guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let credentials = "\(username):\(password)"
    guard let data = credentials.data(using: .utf8) else { return nil }
    return "Basic \(data.base64EncodedString())"
  }

  /// Default local Mac daemon profile.
  public static var defaultLocal: ServerProfile {
    let downloadDirPresets = CorePlatformAdapter.defaultLocalDownloadsPath.map { [$0] } ?? []
    return ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Local Mac",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      downloadDirPresets: downloadDirPresets
    )
  }

  /// Sample template profile for configuring a remote daemon.
  public static var sampleRemoteTemplate: ServerProfile {
    ServerProfile(
      name: "Remote Mac mini",
      host: "192.168.1.100",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      downloadDirPresets: []
    )
  }
}
