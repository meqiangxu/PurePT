import CryptoKit
import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Alternative connection address belonging to a single configured `ServerProfile`.
public struct ServerEndpoint: Codable, Identifiable, Equatable, Hashable, Sendable {
  /// Stable unique identifier for this endpoint entry.
  public var id: UUID
  /// Optional user-facing label such as LAN, VPN, or Remote.
  public var label: String
  /// Hostname or IP address of the daemon endpoint.
  public var host: String
  /// TCP port of the daemon endpoint.
  public var port: Int
  /// HTTP path to the daemon RPC or WebUI API endpoint.
  public var rpcPath: String
  /// Whether `rpcPath` is already percent-encoded.
  public var rpcPathIsPercentEncoded: Bool
  /// Whether HTTPS transport with strict certificate validation is used.
  public var useHTTPS: Bool
  /// Whether the user has explicitly reviewed and approved this alternative for failover.
  public var isApproved: Bool
  /// Whether this endpoint participates in failover attempts when approved.
  public var isEnabled: Bool
  /// Whether stored profile credentials may be sent to this endpoint's origin on failover.
  public var allowStoredCredentials: Bool

  /// Creates an endpoint entry for a server profile.
  public init(
    id: UUID = UUID(),
    label: String = "",
    host: String,
    port: Int = 9091,
    rpcPath: String = "/transmission/rpc",
    rpcPathIsPercentEncoded: Bool = false,
    useHTTPS: Bool = false,
    isApproved: Bool = false,
    isEnabled: Bool = true,
    allowStoredCredentials: Bool = false
  ) {
    self.id = id
    self.label = label
    self.host = host
    self.port = port
    self.rpcPath = rpcPath
    self.rpcPathIsPercentEncoded = rpcPathIsPercentEncoded
    self.useHTTPS = useHTTPS
    self.isApproved = isApproved
    self.isEnabled = isEnabled
    self.allowStoredCredentials = allowStoredCredentials
  }

  /// Coding keys serialized for persistent storage and settings backups.
  public enum CodingKeys: String, CodingKey {
    /// Unique endpoint identifier key.
    case id
    /// Optional user label key.
    case label
    /// Hostname or IP address key.
    case host
    /// TCP port key.
    case port
    /// RPC or WebUI API path key.
    case rpcPath
    /// Percent-encoding flag key.
    case rpcPathIsPercentEncoded
    /// HTTPS toggle key.
    case useHTTPS
    /// Explicit approval flag key.
    case isApproved
    /// Enabled toggle key.
    case isEnabled
    /// Explicit cross-origin credential forwarding approval key.
    case allowStoredCredentials
  }

  /// Decodes an endpoint while defaulting newly added flags safely (fail-closed).
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(Int.self, forKey: .port)
    rpcPath = try container.decode(String.self, forKey: .rpcPath)
    rpcPathIsPercentEncoded =
      try container.decodeIfPresent(Bool.self, forKey: .rpcPathIsPercentEncoded) ?? false
    useHTTPS = try container.decode(Bool.self, forKey: .useHTTPS)
    isApproved = try container.decodeIfPresent(Bool.self, forKey: .isApproved) ?? false
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    allowStoredCredentials =
      try container.decodeIfPresent(Bool.self, forKey: .allowStoredCredentials) ?? false
  }

  /// Encodes endpoint configuration without secrets.
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(label, forKey: .label)
    try container.encode(host, forKey: .host)
    try container.encode(port, forKey: .port)
    try container.encode(rpcPath, forKey: .rpcPath)
    if rpcPathIsPercentEncoded {
      try container.encode(true, forKey: .rpcPathIsPercentEncoded)
    }
    try container.encode(useHTTPS, forKey: .useHTTPS)
    try container.encode(isApproved, forKey: .isApproved)
    try container.encode(isEnabled, forKey: .isEnabled)
    if allowStoredCredentials {
      try container.encode(true, forKey: .allowStoredCredentials)
    }
  }

  /// Formatted `host:port` string, bracketing bare IPv6 literals.
  public var displayAddress: String {
    ServerEndpointNormalizer.canonicalDisplayAddress(host: host, port: port)
  }

  /// Network scope classification (`loopback`, `LAN`, `Tailscale`, or `remote`).
  public var scope: ServerEndpointScope {
    ServerEndpointScope.classify(host: host)
  }

  /// Canonical lowercase origin (`scheme://host:port`) used to enforce credential boundaries.
  public var normalizedOrigin: String? {
    ServerEndpointNormalizer.normalizedOrigin(useHTTPS: useHTTPS, host: host, port: port)
  }

  /// Canonical endpoint key scoped to `engine`.
  public func normalizedEndpointKey(for engine: EngineKind) -> String {
    ServerEndpointNormalizer.normalizedEndpointKey(
      useHTTPS: useHTTPS,
      host: host,
      port: port,
      rpcPath: rpcPath,
      engine: engine,
      isPercentEncoded: rpcPathIsPercentEncoded
    )
  }

  /// Resolved HTTP(S) RPC URL for `engine`, or `nil` when host or port is invalid.
  public func rpcURL(for engine: EngineKind) -> URL? {
    ServerEndpointNormalizer.resolveRPCURL(
      useHTTPS: useHTTPS,
      host: host,
      port: port,
      rpcPath: rpcPath,
      engine: engine,
      isPercentEncoded: rpcPathIsPercentEncoded
    )
  }

  /// Returns a copy requiring fresh approval and credential review (for example after restore).
  public func requiringReview() -> ServerEndpoint {
    var copy = self
    copy.isApproved = false
    copy.allowStoredCredentials = false
    return copy
  }

  /// Returns a copy with any URL query string stripped from `rpcPath`.
  public func strippingRPCPathQuery() -> (endpoint: ServerEndpoint, strippedQuery: Bool) {
    guard let queryStart = rpcPath.firstIndex(of: "?") else {
      return (self, false)
    }
    var copy = self
    copy.rpcPath = String(rpcPath[..<queryStart])
    return (copy, true)
  }

  /// Returns `true` when both endpoints share the exact same normalized address and path.
  public func matchesAddress(of other: ServerEndpoint, engine: EngineKind) -> Bool {
    normalizedEndpointKey(for: engine) == other.normalizedEndpointKey(for: engine)
      && rpcPathIsPercentEncoded == other.rpcPathIsPercentEncoded
  }

  /// Deterministically derives a stable primary-endpoint UUID from a profile UUID.
  public static func primaryID(for profileID: UUID) -> UUID {
    let payload = "purept.primary-endpoint.v1:\(profileID.uuidString)"
    let digest = Array(SHA256.hash(data: Data(payload.utf8)).prefix(16))
    var bytes = digest
    // Set UUID version 5 / RFC 4122 variant bits for clean canonical UUID formatting.
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(
      uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
      )
    )
  }
}

/// Reusable endpoint normalization, origin comparison, and deduplication helpers.
public enum ServerEndpointNormalizer: Sendable {
  /// Parses an IPv6 address literal (optionally including a `%zone` suffix).
  public static func parseIPv6Address(_ literal: String) -> in6_addr? {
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

  /// Returns `true` when `addr` is `::1` or IPv4-mapped loopback `::ffff:127.0.0.1`.
  public static func isLoopbackIPv6(_ addr: in6_addr) -> Bool {
    let bytes = withUnsafeBytes(of: addr) { Array($0) }
    guard bytes.count == 16 else { return false }

    if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
      return true
    }
    return bytes.prefix(10).allSatisfy({ $0 == 0 })
      && bytes[10] == 0xFF
      && bytes[11] == 0xFF
      && bytes[12] == 127
      && bytes[13] == 0
      && bytes[14] == 0
      && bytes[15] == 1
  }

  /// Normalizes a raw host string for use in URLs, bracketing bare IPv6 literals.
  public static func normalizedHostForURL(_ rawHost: String) -> String? {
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

  /// Formats a canonical `host:port` string, bracketing bare IPv6 literals.
  public static func canonicalDisplayAddress(host: String, port: Int) -> String {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedHost.hasPrefix("[") && !trimmedHost.hasSuffix("]")
      && trimmedHost.contains(":") && parseIPv6Address(trimmedHost) != nil
    {
      return "[\(trimmedHost)]:\(port)"
    }
    return "\(trimmedHost):\(port)"
  }

  /// Normalizes an RPC or WebUI API path for `engine` without mutating literal paths.
  public static func normalizedRPCPath(_ rawPath: String, engine: EngineKind) -> String {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return engine.defaultRPCPath
    }
    return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
  }

  /// Canonicalizes an IPv6 literal (with optional `%zone`) via `inet_ntop` for equality checks.
  public static func canonicalIPv6Literal(_ rawLiteral: String) -> String? {
    var trimmed = rawLiteral.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
      trimmed = String(trimmed.dropFirst().dropLast())
    }
    let addrPart: String
    let zonePart: String?
    if let percentIndex = trimmed.firstIndex(of: "%") {
      let zone = String(trimmed[trimmed.index(after: percentIndex)...])
      guard !zone.isEmpty, !zone.contains(where: \.isWhitespace) else { return nil }
      addrPart = String(trimmed[..<percentIndex])
      zonePart = zone.lowercased()
    } else {
      addrPart = trimmed
      zonePart = nil
    }

    guard var addr = parseIPv6Address(addrPart) else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)) != nil else {
      return nil
    }
    let endIndex = buffer.firstIndex(of: 0) ?? buffer.endIndex
    let bytes = buffer[..<endIndex].map { UInt8(bitPattern: $0) }
    let canonical = String(decoding: bytes, as: UTF8.self).lowercased()
    if let zonePart {
      return "\(canonical)%\(zonePart)"
    }
    return canonical
  }

  /// Normalizes a host for equality comparisons, compressing IPv6 and trimming trailing dots.
  public static func canonicalComparisonHost(_ rawHost: String) -> String? {
    guard let urlHost = normalizedHostForURL(rawHost) else { return nil }
    if urlHost.hasPrefix("[") && urlHost.hasSuffix("]") {
      let inner = String(urlHost.dropFirst().dropLast())
      guard let canonicalIPv6 = canonicalIPv6Literal(inner) else { return nil }
      return "[\(canonicalIPv6)]"
    }
    var canonical = urlHost.lowercased()
    while canonical.hasSuffix(".") && canonical.count > 1 {
      canonical.removeLast()
    }
    return canonical
  }

  /// Returns a canonical comparison key compressing IPv6 literals and trailing qBittorrent slashes.
  public static func canonicalComparisonKey(
    useHTTPS: Bool,
    host: String,
    port: Int,
    rpcPath: String,
    engine: EngineKind,
    isPercentEncoded: Bool = false
  ) -> String {
    let hostKey =
      canonicalComparisonHost(host)
      ?? normalizedHostForURL(host)?.lowercased()
      ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var pathKey = normalizedRPCPath(rpcPath, engine: engine)
    if engine == .qbittorrent {
      let pathPart: String
      let queryPart: String?
      if let queryIndex = pathKey.firstIndex(of: "?") {
        pathPart = String(pathKey[..<queryIndex])
        queryPart = String(pathKey[queryIndex...])
      } else {
        pathPart = pathKey
        queryPart = nil
      }
      var trimmedPath = pathPart
      while trimmedPath.count > 1 && trimmedPath.hasSuffix("/") {
        trimmedPath.removeLast()
      }
      pathKey = trimmedPath + (queryPart ?? "")
    }
    let scheme = useHTTPS ? "https" : "http"
    let baseKey = "\(scheme)://\(hostKey):\(port)\(pathKey)"
    return isPercentEncoded && pathKey.prefix(while: { $0 != "?" }).contains("%")
      ? "encoded:\(baseKey)"
      : baseKey
  }

  /// Returns a canonical lowercase origin (`scheme://host:port`), or `nil` if invalid.
  public static func normalizedOrigin(useHTTPS: Bool, host: String, port: Int) -> String? {
    guard (1...65535).contains(port), let urlHost = normalizedHostForURL(host) else {
      return nil
    }
    var canonicalHost = urlHost.lowercased()
    // Strip trailing DNS root dot so `nas.local.` and `nas.local` share one origin.
    while canonicalHost.hasSuffix(".") && canonicalHost.count > 1 {
      canonicalHost.removeLast()
    }
    let scheme = useHTTPS ? "https" : "http"
    return "\(scheme)://\(canonicalHost):\(port)"
  }

  /// Returns a canonical lowercase endpoint key combining scheme, host, port, and path.
  public static func normalizedEndpointKey(
    useHTTPS: Bool,
    host: String,
    port: Int,
    rpcPath: String,
    engine: EngineKind,
    isPercentEncoded: Bool = false
  ) -> String {
    let rawHost =
      normalizedHostForURL(host)?.lowercased()
      ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var canonicalHost = rawHost
    while canonicalHost.hasSuffix(".") && canonicalHost.count > 1 {
      canonicalHost.removeLast()
    }
    let normalizedPath = normalizedRPCPath(rpcPath, engine: engine)
    let scheme = useHTTPS ? "https" : "http"
    let baseKey = "\(scheme)://\(canonicalHost):\(port)\(normalizedPath)"
    return isPercentEncoded ? "encoded:\(baseKey)" : baseKey
  }

  /// Resolves an HTTP(S) RPC URL from endpoint components, returning `nil` if invalid.
  public static func resolveRPCURL(
    useHTTPS: Bool,
    host: String,
    port: Int,
    rpcPath: String,
    engine: EngineKind,
    isPercentEncoded: Bool = false
  ) -> URL? {
    guard let normalizedHost = normalizedHostForURL(host), (1...65535).contains(port) else {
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
    } else if isPercentEncoded {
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

  /// Returns `true` when switching from `source` to `target` would downgrade HTTPS to HTTP.
  public static func isHTTPSDowngrade(from source: ServerEndpoint, to target: ServerEndpoint)
    -> Bool
  {
    source.useHTTPS && !target.useHTTPS
  }

  /// Returns `true` when two endpoints share the same scheme, normalized host, and port.
  public static func hasSameOrigin(_ lhs: ServerEndpoint, _ rhs: ServerEndpoint) -> Bool {
    guard let leftOrigin = lhs.normalizedOrigin, let rightOrigin = rhs.normalizedOrigin else {
      return false
    }
    return leftOrigin == rightOrigin
  }

  /// Deduplicates endpoints in order by canonical key, optionally excluding a primary key.
  public static func deduplicate(
    _ endpoints: [ServerEndpoint],
    engine: EngineKind,
    excludingPrimaryKey: String? = nil
  ) -> [ServerEndpoint] {
    var seenKeys = Set<String>()
    if let excludingPrimaryKey, !excludingPrimaryKey.isEmpty {
      seenKeys.insert(excludingPrimaryKey)
    }
    var seenIDs = Set<UUID>()
    var result: [ServerEndpoint] = []
    result.reserveCapacity(endpoints.count)

    for endpoint in endpoints {
      let key = endpoint.normalizedEndpointKey(for: engine)
      guard seenIDs.insert(endpoint.id).inserted, seenKeys.insert(key).inserted else {
        continue
      }
      result.append(endpoint)
    }
    return result
  }

  /// Returns a normalized copy of `endpoint` suitable for validation and storage.
  public static func normalized(
    _ endpoint: ServerEndpoint,
    engine: EngineKind
  ) -> ServerEndpoint {
    var copy = endpoint
    copy.label = endpoint.label.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.host = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.rpcPath = normalizedRPCPath(endpoint.rpcPath, engine: engine)
    return copy
  }
}

/// Lightweight, secret-free server identity snapshot used to verify failover targets.
public struct ServerIdentitySnapshot: Equatable, Sendable {
  /// Maximum number of canonical infohashes retained for overlap checks.
  public static let maxSampleHashes = 32

  /// Daemon engine kind.
  public let engine: EngineKind
  /// Daemon version string reported by `getSession`.
  public let daemonVersion: String
  /// Normalized download directory reported by `getSession`.
  public let downloadDir: String
  /// Total number of torrents reported by the daemon.
  public let torrentCount: Int
  /// Deterministic subset of canonical infohashes (lowercase hex, never numeric wire IDs).
  public let sampleInfoHashes: Set<String>

  /// Creates a server identity snapshot from daemon metadata and optional torrents.
  public init(
    engine: EngineKind,
    daemonVersion: String,
    downloadDir: String,
    torrentCount: Int,
    sampleInfoHashes: Set<String>
  ) {
    self.engine = engine
    self.daemonVersion = daemonVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    self.downloadDir = Self.normalizeDir(downloadDir)
    self.torrentCount = max(0, torrentCount)
    self.sampleInfoHashes = Self.boundedSampleHashes(from: sampleInfoHashes)
  }

  /// Selects up to `limit` lexicographically smallest canonical infohashes from `ids`.
  public static func sampleCanonicalInfoHashes(
    from ids: some Sequence<TorrentID>,
    limit: Int = maxSampleHashes
  ) -> Set<String> {
    guard limit > 0 else { return [] }
    var smallest: [String] = []
    smallest.reserveCapacity(min(limit, Self.maxSampleHashes))
    for id in ids {
      let candidate = id.rawValue
      if smallest.count == limit, let currentMax = smallest.last, candidate >= currentMax {
        continue
      }
      guard id.isCanonicalInfoHash else { continue }
      insertSmallestUnique(candidate, into: &smallest, limit: limit)
    }
    return Set(smallest)
  }

  /// Builds an identity snapshot from live session data and fetched torrents.
  public static func capture(
    engine: EngineKind,
    session: SessionConfig,
    stats: SessionStats,
    torrents: [Torrent]
  ) -> ServerIdentitySnapshot {
    ServerIdentitySnapshot(
      engine: engine,
      daemonVersion: session.version,
      downloadDir: session.downloadDir,
      torrentCount: max(stats.torrentCount, torrents.count),
      sampleInfoHashes: sampleCanonicalInfoHashes(from: torrents.lazy.map(\.id))
    )
  }

  /// Builds an identity snapshot from live session data and compact fleet summaries.
  public static func capture(
    engine: EngineKind,
    session: SessionConfig,
    stats: SessionStats,
    summaries: [FleetTorrentSummary]
  ) -> ServerIdentitySnapshot {
    ServerIdentitySnapshot(
      engine: engine,
      daemonVersion: session.version,
      downloadDir: session.downloadDir,
      torrentCount: max(stats.torrentCount, summaries.count),
      sampleInfoHashes: sampleCanonicalInfoHashes(from: summaries.lazy.map(\.id))
    )
  }

  private static func boundedSampleHashes(
    from hashes: Set<String>,
    limit: Int = maxSampleHashes
  ) -> Set<String> {
    guard limit > 0 else { return [] }
    if hashes.count <= limit {
      return hashes
    }
    var smallest: [String] = []
    smallest.reserveCapacity(min(limit, Self.maxSampleHashes))
    for candidate in hashes {
      if smallest.count == limit, let currentMax = smallest.last, candidate >= currentMax {
        continue
      }
      insertSmallestUnique(candidate, into: &smallest, limit: limit)
    }
    return Set(smallest)
  }

  private static func insertSmallestUnique(
    _ candidate: String,
    into smallest: inout [String],
    limit: Int
  ) {
    var low = 0
    var high = smallest.count
    while low < high {
      let mid = low + (high - low) / 2
      if smallest[mid] < candidate {
        low = mid + 1
      } else {
        high = mid
      }
    }
    if low < smallest.count && smallest[low] == candidate {
      return
    }
    if low == limit {
      return
    }
    smallest.insert(candidate, at: low)
    if smallest.count > limit {
      smallest.removeLast()
    }
  }

  private static func normalizeDir(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.count > 1 && trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed
  }
}

/// Outcome of comparing a failover candidate's identity against a verified baseline.
public enum ServerIdentityMatch: Equatable, Sendable {
  /// Candidate matches the previously verified daemon.
  case match(overlapCount: Int)
  /// Identity cannot be proven (for example no baseline yet or empty torrent lists differ).
  case uncertain(reason: String)
  /// Candidate appears to be a different daemon (wrong engine or disjoint torrent sets).
  case mismatch(reason: String, overlapCount: Int)
}

/// Compares candidate daemon identity snapshots against the active server's baseline.
public enum ServerIdentityVerifier: Sendable {
  /// Evaluates whether `candidate` represents the same daemon as `baseline`.
  public static func compare(
    baseline: ServerIdentitySnapshot?,
    candidate: ServerIdentitySnapshot
  ) -> ServerIdentityMatch {
    guard let baseline else {
      return .uncertain(
        reason: L10n.string(
          "No verified server baseline exists yet. "
            + "Confirm this address reaches the intended server."
        )
      )
    }

    guard baseline.engine == candidate.engine else {
      return .mismatch(
        reason: L10n.format(
          "Backend engine changed from %@ to %@.",
          baseline.engine.displayName,
          candidate.engine.displayName
        ),
        overlapCount: 0
      )
    }

    if !baseline.sampleInfoHashes.isEmpty && !candidate.sampleInfoHashes.isEmpty {
      let overlap = baseline.sampleInfoHashes.intersection(candidate.sampleInfoHashes).count
      if overlap == 0 {
        return .mismatch(
          reason: L10n.string(
            "The torrent list at this address does not match the previously connected server."
          ),
          overlapCount: 0
        )
      }

      let downloadDirDiffers =
        !baseline.downloadDir.isEmpty && !candidate.downloadDir.isEmpty
        && baseline.downloadDir != candidate.downloadDir
      let versionDiffers =
        !baseline.daemonVersion.isEmpty && !candidate.daemonVersion.isEmpty
        && baseline.daemonVersion != candidate.daemonVersion
      let baselineDistinctCount = baseline.sampleInfoHashes.count - overlap
      let candidateDistinctCount = candidate.sampleInfoHashes.count - overlap
      let maxSampleCount = max(baseline.sampleInfoHashes.count, candidate.sampleInfoHashes.count)
      let hasDisjointRemaining = baselineDistinctCount > 0 && candidateDistinctCount > 0
      let hasContradictoryMetadata = downloadDirDiffers || versionDiffers
      let isSparseOverlap = overlap * 2 < maxSampleCount
      let isSingleHashConflict =
        overlap == 1 && hasDisjointRemaining && hasContradictoryMetadata

      if (isSparseOverlap && (hasContradictoryMetadata || hasDisjointRemaining))
        || isSingleHashConflict
      {
        return .uncertain(
          reason: sparseOverlapReason(
            overlap: overlap,
            maxSampleCount: maxSampleCount,
            downloadDirDiffers: downloadDirDiffers,
            versionDiffers: versionDiffers
          )
        )
      }

      return .match(overlapCount: overlap)
    }

    if baseline.torrentCount == 0 && candidate.torrentCount == 0 {
      if !baseline.downloadDir.isEmpty && !candidate.downloadDir.isEmpty
        && baseline.downloadDir != candidate.downloadDir
      {
        return .uncertain(
          reason: L10n.string(
            "Both servers have no torrents, and their download directories differ."
          )
        )
      }
      if !baseline.daemonVersion.isEmpty && !candidate.daemonVersion.isEmpty
        && baseline.daemonVersion != candidate.daemonVersion
      {
        return .uncertain(
          reason: L10n.format(
            "Daemon version changed from %@ to %@ while torrent lists are empty.",
            baseline.daemonVersion,
            candidate.daemonVersion
          )
        )
      }
      return .uncertain(
        reason: L10n.string(
          "Server has no torrents to verify identity across addresses. Confirm before switching."
        )
      )
    }

    if baseline.torrentCount != candidate.torrentCount && baseline.torrentCount == 0 {
      return .uncertain(
        reason: L10n.string(
          "The new address reports torrents where the previous session had none."
        )
      )
    }

    return .mismatch(
      reason: L10n.string(
        "The torrent list at this address does not match the previously connected server."
      ),
      overlapCount: 0
    )
  }

  private static func sparseOverlapReason(
    overlap: Int,
    maxSampleCount: Int,
    downloadDirDiffers: Bool,
    versionDiffers: Bool
  ) -> String {
    if downloadDirDiffers && versionDiffers {
      return L10n.format(
        "Only %lld of %lld sampled torrent(s) match, and both the download directory and "
          + "daemon version differ. Confirm before switching.",
        Int64(overlap),
        Int64(maxSampleCount)
      )
    }
    if downloadDirDiffers {
      return L10n.format(
        "Only %lld of %lld sampled torrent(s) match, and the download directory differs. "
          + "Confirm before switching.",
        Int64(overlap),
        Int64(maxSampleCount)
      )
    }
    if versionDiffers {
      return L10n.format(
        "Only %lld of %lld sampled torrent(s) match, and the daemon version differs. "
          + "Confirm before switching.",
        Int64(overlap),
        Int64(maxSampleCount)
      )
    }
    return L10n.format(
      "Only %lld of %lld sampled torrent(s) match the previously connected server. "
        + "Confirm before switching.",
      Int64(overlap),
      Int64(maxSampleCount)
    )
  }
}

/// Strictly redacted outcome of a connection or probe attempt against one endpoint.
public struct ServerEndpointConnectionRecord: Equatable, Sendable {
  /// Endpoint UUID attempted.
  public let endpointID: UUID
  /// Redacted `host:port` display address.
  public let displayAddress: String
  /// Whether the attempt succeeded.
  public let succeeded: Bool
  /// Timestamp of the attempt.
  public let timestamp: Date
  /// Redacted status or error summary.
  public let redactedMessage: String?
  /// Failure classification when `succeeded` is `false`.
  public let failureKind: EndpointFailureClassification?
  /// Daemon version reported on success.
  public let daemonVersion: String?
  /// Whether PT Safe Mode was verified on success.
  public let isPTSafe: Bool?

  /// Creates a strictly redacted endpoint connection record.
  public init(
    endpointID: UUID,
    displayAddress: String,
    succeeded: Bool,
    timestamp: Date = Date(),
    redactedMessage: String? = nil,
    failureKind: EndpointFailureClassification? = nil,
    daemonVersion: String? = nil,
    isPTSafe: Bool? = nil
  ) {
    self.endpointID = endpointID
    self.displayAddress = SensitiveTextRedactor.redactSensitiveText(displayAddress)
    self.succeeded = succeeded
    self.timestamp = timestamp
    if let redactedMessage, !redactedMessage.isEmpty {
      self.redactedMessage = SensitiveTextRedactor.redactSensitiveText(redactedMessage)
    } else {
      self.redactedMessage = nil
    }
    self.failureKind = failureKind
    self.daemonVersion = daemonVersion
    self.isPTSafe = isPTSafe
  }
}

/// Pending confirmation raised when failover reaches an endpoint with uncertain server identity.
public struct ServerEndpointSwitchConfirmationRequest: Identifiable, Equatable, Sendable {
  /// Unique request identifier.
  public let id: UUID
  /// Owning server profile UUID.
  public let profileID: UUID
  /// Currently configured or last active endpoint.
  public let fromEndpoint: ServerEndpoint
  /// Candidate alternative endpoint awaiting user confirmation.
  public let candidateEndpoint: ServerEndpoint
  /// Redacted localized explanation of why confirmation is required.
  public let reason: String
  /// Daemon version reported by the candidate.
  public let candidateVersion: String
  /// Torrent count reported by the candidate.
  public let candidateTorrentCount: Int
  /// Torrent count from the previous baseline, if known.
  public let baselineTorrentCount: Int
  /// Number of overlapping canonical infohashes found.
  public let overlappingTorrentCount: Int
  /// Whether PT Safe Mode was verified on the candidate.
  public let isPTSafe: Bool
  /// Captured identity snapshot for adopting after user confirmation.
  public let candidateIdentity: ServerIdentitySnapshot

  /// Creates an endpoint switch confirmation request.
  public init(
    id: UUID = UUID(),
    profileID: UUID,
    fromEndpoint: ServerEndpoint,
    candidateEndpoint: ServerEndpoint,
    reason: String,
    candidateVersion: String,
    candidateTorrentCount: Int,
    baselineTorrentCount: Int,
    overlappingTorrentCount: Int,
    isPTSafe: Bool,
    candidateIdentity: ServerIdentitySnapshot
  ) {
    self.id = id
    self.profileID = profileID
    self.fromEndpoint = fromEndpoint
    self.candidateEndpoint = candidateEndpoint
    self.reason = SensitiveTextRedactor.redactSensitiveText(reason)
    self.candidateVersion = candidateVersion
    self.candidateTorrentCount = max(0, candidateTorrentCount)
    self.baselineTorrentCount = max(0, baselineTorrentCount)
    self.overlappingTorrentCount = max(0, overlappingTorrentCount)
    self.isPTSafe = isPTSafe
    self.candidateIdentity = candidateIdentity
  }
}
