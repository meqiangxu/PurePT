import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Network scope classification used for endpoint badges and tailored connectivity diagnostics.
public enum ServerEndpointScope: String, Equatable, Sendable {
  /// Loopback host (`localhost`, `127.0.0.1`, `::1`).
  case loopback
  /// Private LAN host (RFC 1918, IPv4/IPv6 link-local, ULA, `.local`, or single-label name).
  case localNetwork
  /// Tailscale CGNAT (`100.64.0.0/10`), ULA (`fd7a:115c:a1e0::/48`), or `*.ts.net` hostname.
  case tailscale
  /// Public hostname or IP address (for example an HTTPS reverse proxy).
  case remote

  /// Localized short badge label describing the scope.
  public var displayLabel: String {
    switch self {
    case .loopback:
      return L10n.string("Loopback")
    case .localNetwork:
      return L10n.string("LAN")
    case .tailscale:
      return L10n.string("Tailscale")
    case .remote:
      return L10n.string("Remote")
    }
  }

  /// Classifies a host string (or full URL string) into loopback, LAN, Tailscale, or remote scope.
  public static func classify(host rawHost: String) -> ServerEndpointScope {
    var normalized = extractHostCandidate(from: rawHost)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
      normalized = String(normalized.dropFirst().dropLast())
    }
    if let percentIndex = normalized.firstIndex(of: "%") {
      normalized = String(normalized[..<percentIndex])
    }
    while normalized.hasSuffix(".") && normalized.count > 1 {
      normalized.removeLast()
    }
    let lowered = normalized.lowercased()
    guard !lowered.isEmpty else { return .remote }

    if lowered == "localhost" || lowered.hasSuffix(".localhost") {
      return .loopback
    }
    if lowered == "ts.net" || lowered.hasSuffix(".ts.net") {
      return .tailscale
    }
    if lowered.hasSuffix(".local") || lowered.hasSuffix(".home.arpa")
      || lowered.hasSuffix(".lan")
    {
      return .localNetwork
    }

    if let ipv4 = parseIPv4(lowered) {
      return classifyIPv4(ipv4)
    }
    if let ipv6Bytes = parseIPv6Bytes(lowered) {
      return classifyIPv6(ipv6Bytes)
    }

    // Single-label hostnames (e.g., "nas", "seedbox") typically resolve over LAN/mDNS.
    if !lowered.contains(".") && !lowered.contains(":") {
      return .localNetwork
    }
    return .remote
  }

  private static func extractHostCandidate(from raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.contains("://"),
      let components = URLComponents(string: trimmed),
      let host = components.host
    else {
      return trimmed
    }
    return host
  }

  private static func parseIPv4(_ literal: String) -> (UInt8, UInt8, UInt8, UInt8)? {
    var addr = in_addr()
    let parsed = literal.withCString { inet_pton(AF_INET, $0, &addr) }
    guard parsed == 1 else { return nil }
    let bytes = withUnsafeBytes(of: addr) { Array($0) }
    guard bytes.count == 4 else { return nil }
    return (bytes[0], bytes[1], bytes[2], bytes[3])
  }

  private static func parseIPv6Bytes(_ literal: String) -> [UInt8]? {
    var addr = in6_addr()
    let parsed = literal.withCString { inet_pton(AF_INET6, $0, &addr) }
    guard parsed == 1 else { return nil }
    let bytes = withUnsafeBytes(of: addr) { Array($0) }
    return bytes.count == 16 ? bytes : nil
  }

  private static func classifyIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> ServerEndpointScope {
    let (a, b, _, _) = octets
    if a == 127 {
      return .loopback
    }
    // Tailscale uses CGNAT 100.64.0.0/10.
    if a == 100 && (64...127).contains(b) {
      return .tailscale
    }
    // RFC 1918 private ranges and IPv4 link-local (169.254.0.0/16).
    if a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
      || (a == 169 && b == 254)
    {
      return .localNetwork
    }
    return .remote
  }

  private static func classifyIPv6(_ bytes: [UInt8]) -> ServerEndpointScope {
    // ::1 loopback.
    if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
      return .loopback
    }
    // IPv4-mapped IPv6 (::ffff:a.b.c.d).
    if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
      return classifyIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    // Tailscale IPv6 ULA prefix: fd7a:115c:a1e0::/48.
    if bytes[0] == 0xfd && bytes[1] == 0x7a && bytes[2] == 0x11 && bytes[3] == 0x5c
      && bytes[4] == 0xa1 && bytes[5] == 0xe0
    {
      return .tailscale
    }
    // Link-local fe80::/10.
    if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 {
      return .localNetwork
    }
    // Unique local address fc00::/7.
    if (bytes[0] & 0xfe) == 0xfc {
      return .localNetwork
    }
    return .remote
  }
}

/// Controls how editing an existing server handles its stored Keychain password.
public enum DraftCredentialMode: String, CaseIterable, Identifiable, Equatable, Sendable {
  /// Retain the password currently stored in Keychain without re-entering it.
  case keepExisting
  /// Store the password entered in the draft (clearing the Keychain entry if empty).
  case replace
  /// Explicitly delete any password stored in Keychain for this server.
  case clear

  /// Stable identifier matching the raw value.
  public var id: String { rawValue }
}

/// Validation errors produced before attempting network connectivity or persistence.
public enum ServerEndpointValidationError: LocalizedError, Equatable, Sendable {
  /// Host field is empty or whitespace-only.
  case emptyHost
  /// User attempted to embed username/password inside the host or pasted URL.
  case embeddedCredentialsNotAllowed
  /// Pasted URL used a scheme other than `http` or `https`.
  case unsupportedScheme(String)
  /// Port is missing, non-numeric, or outside `1...65535`.
  case invalidPort
  /// Base or RPC path contains whitespace, control characters, or URL fragments.
  case invalidBasePath
  /// Combined host, port, scheme, and path do not form a valid HTTP(S) URL.
  case invalidEndpointURL

  /// Localized, redacted description safe to display in UI and logs.
  public var errorDescription: String? {
    switch self {
    case .emptyHost:
      return L10n.string("Host cannot be empty.")
    case .embeddedCredentialsNotAllowed:
      return L10n.string(
        "Remove embedded credentials from the URL and enter them in Username and Password instead."
      )
    case .unsupportedScheme(let scheme):
      return L10n.format(
        "Unsupported URL scheme \"%@\". Use http or https.",
        SensitiveTextRedactor.redactSensitiveText(scheme)
      )
    case .invalidPort:
      return L10n.string("Port must be a number between 1 and 65535.")
    case .invalidBasePath:
      return L10n.string("Base path cannot contain spaces, control characters, or # fragments.")
    case .invalidEndpointURL:
      return L10n.string("Host, port, and base path do not form a valid HTTP or HTTPS URL.")
    }
  }
}

/// Editable, pure-Swift draft representing one Transmission or qBittorrent server configuration.
public struct ServerEndpointDraft: Equatable, Sendable {
  /// User-facing server display name (defaults to host when empty).
  public var name: String
  /// Target daemon engine kind.
  public var engine: EngineKind
  /// Hostname, LAN/Tailscale IP, IPv6 literal, or pasted HTTP(S) URL.
  public var host: String
  /// Raw port input text (validated to `1...65535`).
  public var portText: String
  /// Custom reverse-proxy base path or engine RPC/API path.
  public var basePath: String
  /// Whether HTTPS transport (with strict certificate validation) is enabled.
  public var useHTTPS: Bool
  /// Optional authentication username.
  public var username: String
  /// Transient password input (never pre-populated from Keychain).
  public var password: String
  /// Policy controlling how the Keychain password is updated on save.
  public var credentialMode: DraftCredentialMode
  /// Whether a password is already stored in Keychain for the server being edited.
  public var hasStoredPassword: Bool
  /// Port explicitly supplied by a pasted URL so engine-correction switches keep it intact.
  var explicitPort: Int?

  /// Compares user-visible draft fields, ignoring transient explicit-port tracking.
  public static func == (lhs: ServerEndpointDraft, rhs: ServerEndpointDraft) -> Bool {
    lhs.name == rhs.name
      && lhs.engine == rhs.engine
      && lhs.host == rhs.host
      && lhs.portText == rhs.portText
      && lhs.basePath == rhs.basePath
      && lhs.useHTTPS == rhs.useHTTPS
      && lhs.username == rhs.username
      && lhs.password == rhs.password
      && lhs.credentialMode == rhs.credentialMode
      && lhs.hasStoredPassword == rhs.hasStoredPassword
  }

  /// Creates a new draft for adding or configuring a server.
  public init(
    name: String = "",
    engine: EngineKind = .transmission,
    host: String = "",
    portText: String? = nil,
    basePath: String? = nil,
    useHTTPS: Bool = false,
    username: String = "",
    password: String = "",
    credentialMode: DraftCredentialMode = .replace,
    hasStoredPassword: Bool = false
  ) {
    self.name = name
    self.engine = engine
    self.host = host
    self.portText = portText ?? String(engine.defaultPort)
    self.basePath = basePath ?? engine.defaultRPCPath
    self.useHTTPS = useHTTPS
    self.username = username
    self.password = password
    self.credentialMode = credentialMode
    self.hasStoredPassword = hasStoredPassword
  }

  /// Creates a draft pre-filled with non-secret metadata from an existing `ServerProfile`.
  ///
  /// Passwords are never copied into form state; `credentialMode` defaults to `.keepExisting` when
  /// a credential is already stored in Keychain.
  public init(editing profile: ServerProfile, hasStoredPassword: Bool) {
    self.name = profile.name
    self.engine = profile.engine
    self.host = profile.host
    self.portText = String(profile.port)
    if !profile.rpcPathIsPercentEncoded, profile.rpcPath.contains("%"),
      let url = profile.rpcURL,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    {
      let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
      self.basePath = components.percentEncodedPath + query
    } else {
      self.basePath = profile.rpcPath
    }
    self.useHTTPS = profile.useHTTPS
    self.username = profile.username
    self.password = ""
    self.hasStoredPassword = hasStoredPassword
    self.credentialMode = hasStoredPassword ? .keepExisting : .replace
  }

  /// Switches the target engine while updating default port and base path if uncustomized.
  public mutating func applyEngineChange(_ newEngine: EngineKind) {
    let previousEngine = engine
    guard previousEngine != newEngine else { return }
    engine = newEngine

    let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
    let parsedPort = Int(trimmedPort)
    let isPreservedExplicitPort = parsedPort != nil && parsedPort == explicitPort
    if !isPreservedExplicitPort
      && (trimmedPort.isEmpty || parsedPort == previousEngine.defaultPort)
    {
      portText = String(newEngine.defaultPort)
      explicitPort = nil
    }

    let trimmedPath = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
    let pathPart: String
    let querySuffix: String
    if let queryIndex = trimmedPath.firstIndex(of: "?") {
      pathPart = String(trimmedPath[..<queryIndex])
      let rawQuery = trimmedPath[trimmedPath.index(after: queryIndex)...]
      querySuffix = rawQuery.isEmpty ? "" : "?\(rawQuery)"
    } else {
      pathPart = trimmedPath
      querySuffix = ""
    }
    if pathPart.isEmpty || pathPart == "/" || pathPart == previousEngine.defaultRPCPath {
      basePath = newEngine.defaultRPCPath + querySuffix
    }
  }

  /// Updates the HTTPS flag while keeping custom daemon ports intact.
  public mutating func applyHTTPSChange(_ enabled: Bool) {
    guard useHTTPS != enabled else { return }
    useHTTPS = enabled
    let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
    if enabled && trimmedPort == "80" {
      portText = "443"
      explicitPort = nil
    } else if !enabled && trimmedPort == "443" {
      portText = String(engine.defaultPort)
      explicitPort = nil
    }
  }

  /// Classifies the normalized or best-effort host into loopback, LAN, Tailscale, or remote scope.
  public var endpointScope: ServerEndpointScope {
    ServerEndpointScope.classify(host: host)
  }

  /// Returns a validated, strictly redacted endpoint preview string, or `nil` when incomplete.
  public var redactedEndpointPreview: String? {
    guard let draft = try? normalized() else { return nil }
    return draft.makeCandidateProfile(id: UUID(), password: "").redactedRPCEndpoint
  }

  /// Normalizes a custom reverse-proxy base path or RPC/API path for the target engine.
  public static func normalizedRPCPath(_ rawPath: String, engine: EngineKind) throws -> String {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.contains("#") else {
      throw ServerEndpointValidationError.invalidBasePath
    }
    if trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
      || trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    {
      throw ServerEndpointValidationError.invalidBasePath
    }
    if trimmed.isEmpty {
      return engine.defaultRPCPath
    }

    let pathPart: String
    let queryPart: String?
    if let queryIndex = trimmed.firstIndex(of: "?") {
      pathPart = String(trimmed[..<queryIndex])
      let rawQuery = String(trimmed[trimmed.index(after: queryIndex)...])
      guard let query = URLComponents(string: "https://example.invalid/?" + rawQuery),
        let queryItems = query.queryItems
      else {
        throw ServerEndpointValidationError.invalidBasePath
      }
      if queryItems.contains(where: { SensitiveTextRedactor.isSensitiveParamName($0.name) }) {
        throw ServerEndpointValidationError.embeddedCredentialsNotAllowed
      }
      queryPart = rawQuery.isEmpty ? nil : rawQuery
    } else {
      pathPart = trimmed
      queryPart = nil
    }

    var normalizedPath = pathPart.hasPrefix("/") ? pathPart : "/\(pathPart)"
    // Transmission posts to the exact route. Only qBittorrent needs an API suffix.
    if engine == .qbittorrent {
      while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
        normalizedPath.removeLast()
      }
    }

    // On edit the stored path already includes the API suffix. Validate only the proxy prefix.
    let suffix = engine.apiSuffix(in: normalizedPath)
    let decodedPath = normalizedPath.removingPercentEncoding ?? normalizedPath
    let proxyPath = String(decodedPath.dropLast(suffix.count))
    guard !decodedPath.contains("://"),
      SensitiveTextRedactor.redactPath(proxyPath, isKnownTrackerURL: false) == proxyPath
    else {
      throw ServerEndpointValidationError.embeddedCredentialsNotAllowed
    }

    if pathPart.isEmpty || (engine == .qbittorrent && normalizedPath == "/") {
      normalizedPath = engine.defaultRPCPath
    } else if engine == .qbittorrent && suffix.isEmpty {
      normalizedPath += engine.defaultRPCPath
    }

    if let queryPart {
      return "\(normalizedPath)?\(queryPart)"
    }
    return normalizedPath
  }

  /// Unpacks a pasted full HTTP(S) URL in `host` into visible host, port, HTTPS, and path fields.
  ///
  /// Returns `true` when `host` was unpacked so subsequent edits to `portText`, `useHTTPS`, or
  /// `basePath` are preserved instead of overwritten by `host`.
  @discardableResult
  public mutating func ingestPastedURLIfNeeded() -> Bool {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmedHost.contains("://") else { return false }
    var copy = self
    do {
      try copy.applyPastedURL(trimmedHost)
      self = copy
      return true
    } catch {
      return false
    }
  }

  /// Validates and normalizes the draft, parsing pasted full HTTP(S) URLs when provided.
  public func normalized() throws -> ServerEndpointDraft {
    var result = self
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedHost.isEmpty else {
      throw ServerEndpointValidationError.emptyHost
    }

    if trimmedHost.contains("://") {
      try result.applyPastedURL(trimmedHost)
    } else {
      if trimmedHost.contains("@") {
        throw ServerEndpointValidationError.embeddedCredentialsNotAllowed
      }
      if trimmedHost.contains(where: { $0.isWhitespace || $0.isNewline })
        || trimmedHost.unicodeScalars.contains(where: {
          CharacterSet.controlCharacters.contains($0)
        })
      {
        throw ServerEndpointValidationError.invalidEndpointURL
      }
      result.host = trimmedHost
    }

    let trimmedPort = result.portText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsedPort = Int(trimmedPort), (1...65535).contains(parsedPort) else {
      throw ServerEndpointValidationError.invalidPort
    }
    result.portText = String(parsedPort)
    result.basePath = try Self.normalizedRPCPath(result.basePath, engine: result.engine)

    let trimmedName = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
    result.name = trimmedName
    result.username = result.username.trimmingCharacters(in: .whitespacesAndNewlines)

    let candidate = result.makeCandidateProfile(id: UUID(), password: "")
    guard candidate.rpcURL != nil else {
      throw ServerEndpointValidationError.invalidEndpointURL
    }
    return result
  }

  /// Builds a validated `ServerProfile` using `id` and applying `credentialMode`.
  public func buildProfile(
    id: UUID = UUID(),
    preservedPassword: String? = nil
  ) throws -> ServerProfile {
    let valid = try normalized()
    let resolvedPassword: String
    switch valid.credentialMode {
    case .keepExisting:
      resolvedPassword = preservedPassword ?? ""
    case .replace:
      resolvedPassword = valid.password
    case .clear:
      resolvedPassword = ""
    }
    return valid.makeCandidateProfile(id: id, password: resolvedPassword)
  }

  /// Maps the draft credential mode to the corresponding `ProfileCredentialUpdate`.
  public var storeCredentialUpdate: ProfileCredentialUpdate {
    switch credentialMode {
    case .keepExisting:
      return .keep
    case .replace:
      return .set
    case .clear:
      return .clear
    }
  }

  private mutating func applyPastedURL(_ rawURL: String) throws {
    guard let components = URLComponents(string: rawURL) else {
      throw ServerEndpointValidationError.invalidEndpointURL
    }
    if components.user != nil || components.password != nil || rawURL.contains("@") {
      throw ServerEndpointValidationError.embeddedCredentialsNotAllowed
    }
    guard let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty else {
      throw ServerEndpointValidationError.invalidEndpointURL
    }
    guard rawScheme == "http" || rawScheme == "https" else {
      throw ServerEndpointValidationError.unsupportedScheme(rawScheme)
    }
    guard let extractedHost = components.host, !extractedHost.isEmpty else {
      throw ServerEndpointValidationError.emptyHost
    }

    useHTTPS = rawScheme == "https"
    if extractedHost.contains(":") && !extractedHost.hasPrefix("[") {
      host = "[\(extractedHost)]"
    } else {
      host = extractedHost
    }

    if let urlPort = components.port {
      portText = String(urlPort)
      explicitPort = urlPort
    } else {
      portText = useHTTPS ? "443" : "80"
      explicitPort = nil
    }

    let urlPath = components.percentEncodedPath
    if !urlPath.isEmpty || components.query != nil {
      basePath = urlPath
      if let query = components.percentEncodedQuery, !query.isEmpty {
        basePath += "?" + query
      }
      _ = try Self.normalizedRPCPath(basePath, engine: engine)
    }
  }

  private func makeCandidateProfile(id: UUID, password: String) -> ServerProfile {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    var profile = ServerProfile(
      id: id,
      name: trimmedName.isEmpty ? host : trimmedName,
      host: host,
      port: parsedPort,
      rpcPath: basePath,
      useHTTPS: useHTTPS,
      username: username,
      password: password,
      engine: engine
    )
    profile.rpcPathIsPercentEncoded = basePath.prefix { $0 != "?" }.contains("%")
    return profile
  }
}

extension EngineKind {
  /// A terminal qBittorrent API route is fixed, even after a proxy prefix named "signature".
  fileprivate func apiSuffix(in path: String) -> Substring {
    guard self == .qbittorrent, path.lowercased().hasSuffix(defaultRPCPath) else { return "" }
    return path.suffix(defaultRPCPath.count)
  }
}

extension ServerProfile {
  /// Redact the proxy and query together, then restore only the fixed API route.
  var redactedRPCEndpoint: String {
    let raw = rpcURL?.absoluteString ?? displayAddress
    guard engine == .qbittorrent, var url = URLComponents(string: raw), url.host != nil,
      password.isEmpty || !raw.contains(password)
    else {
      return ServerConnectionErrorClassifier.redact(raw, secrets: [password])
    }
    url.user = nil
    url.password = nil
    let suffix = engine.apiSuffix(in: url.percentEncodedPath)
    url.percentEncodedPath.removeLast(suffix.count)
    guard let proxy = url.string else {
      return ServerConnectionErrorClassifier.redact(raw, secrets: [password])
    }
    var display = SensitiveTextRedactor.redactSensitiveText(proxy)
    let end = display.firstIndex(of: "?") ?? display.endIndex
    display.insert(contentsOf: suffix, at: end)
    return display
  }
}
