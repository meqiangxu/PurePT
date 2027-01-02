import Foundation

/// Lightweight server setup presets for first-time endpoint configuration.
public enum ServerEndpointPreset: String, CaseIterable, Identifiable, Sendable {
  /// Plain HTTP on the engine's default port for LAN or Tailscale access.
  case lanHTTP
  /// HTTPS reverse proxy on standard port 443 with certificate validation enabled.
  case httpsReverseProxy

  /// Stable identifier matching the preset raw value.
  public var id: String { rawValue }

  /// Localized concise label shown on preset buttons.
  public var title: String {
    switch self {
    case .lanHTTP:
      return L10n.string("LAN / Tailscale HTTP")
    case .httpsReverseProxy:
      return L10n.string("HTTPS Proxy (:443)")
    }
  }
}

/// Errors returned when parsing a pasted full server URL for quick setup.
public enum ServerEndpointURLParseError: LocalizedError, Equatable, Sendable {
  /// Pasted input is empty or whitespace-only.
  case emptyURL
  /// Input cannot be parsed as a valid HTTP or HTTPS URL.
  case invalidURL
  /// URL used a scheme other than `http` or `https`.
  case unsupportedScheme(String)
  /// URL did not include a host name or IP literal.
  case emptyHost
  /// URL specified a port outside `1...65535`.
  case invalidPort
  /// URL path or query contains whitespace, control characters, or `#` fragments.
  case invalidBasePath
  /// URL path or query appears to contain embedded tokens, passkeys, or secrets.
  case sensitivePathOrQuery

  /// Localized, strictly redacted description safe for UI display.
  public var errorDescription: String? {
    switch self {
    case .emptyURL:
      return L10n.string("Paste a full http:// or https:// server URL.")
    case .invalidURL:
      return L10n.string("Could not parse a valid HTTP or HTTPS server URL.")
    case .unsupportedScheme(let scheme):
      return L10n.format(
        "Unsupported URL scheme \"%@\". Use http or https.",
        SensitiveTextRedactor.redactSensitiveText(scheme)
      )
    case .emptyHost:
      return L10n.string("The pasted URL does not contain a host.")
    case .invalidPort:
      return L10n.string("Port must be a number between 1 and 65535.")
    case .invalidBasePath:
      return L10n.string("Base path cannot contain spaces, control characters, or # fragments.")
    case .sensitivePathOrQuery:
      return L10n.string(
        "Remove embedded tokens, passkeys, or secrets from the URL path or query."
      )
    }
  }
}

/// Parsed, password-free components extracted from a pasted HTTP(S) server URL.
public struct ParsedServerURL: Equatable, Sendable {
  /// Normalized host name or bracketed IPv6 literal.
  public let host: String
  /// Resolved TCP port (explicit or scheme default `80` / `443`).
  public let port: Int
  /// Normalized percent-encoded path and optional non-sensitive query string.
  public let basePath: String
  /// Whether the pasted URL explicitly included a path or query component.
  public let hasExplicitPath: Bool
  /// Whether the pasted URL used HTTPS.
  public let useHTTPS: Bool
  /// Engine inferred from URL path or port heuristics, if unambiguous.
  public let suggestedEngine: EngineKind?
  /// Optional non-empty username extracted from URL userinfo (never password).
  public let strippedUserinfoUsername: String?
  /// True when URL userinfo contained a username or password that was stripped.
  public let hadStrippedCredentials: Bool
  /// Whether the pasted URL explicitly included a TCP port.
  public let hasExplicitPort: Bool

  /// Creates a parsed, password-free URL representation.
  public init(
    host: String,
    port: Int,
    basePath: String,
    hasExplicitPath: Bool = true,
    useHTTPS: Bool,
    suggestedEngine: EngineKind?,
    strippedUserinfoUsername: String? = nil,
    hadStrippedCredentials: Bool = false,
    hasExplicitPort: Bool = false
  ) {
    self.host = host
    self.port = port
    self.basePath = basePath
    self.hasExplicitPath = hasExplicitPath
    self.useHTTPS = useHTTPS
    self.suggestedEngine = suggestedEngine
    self.strippedUserinfoUsername = strippedUserinfoUsername
    self.hadStrippedCredentials = hadStrippedCredentials
    self.hasExplicitPort = hasExplicitPort
  }
}

/// Pure-Swift URL parser, engine suggester, and preset helper for Add Server setup.
public enum ServerEndpointSetupHelper: Sendable {
  /// Returns the engine-specific default port placeholder text.
  public static func portPlaceholder(for engine: EngineKind) -> String {
    String(engine.defaultPort)
  }

  /// Returns the engine-specific base/RPC path placeholder text.
  public static func pathPlaceholder(for engine: EngineKind) -> String {
    switch engine {
    case .transmission:
      return "/transmission/rpc"
    case .qbittorrent:
      return "/"
    }
  }

  /// Infers a likely daemon engine from URL path segments or well-known default ports.
  public static func suggestEngine(path: String, port: Int?) -> EngineKind? {
    let loweredPath = path.lowercased()
    if loweredPath.contains("/transmission") {
      return .transmission
    }
    if loweredPath.contains("/api/v2")
      || loweredPath.contains("/qbittorrent")
      || loweredPath.hasSuffix("/qbit")
      || loweredPath.contains("/qbit/")
    {
      return .qbittorrent
    }
    if port == EngineKind.transmission.defaultPort {
      return .transmission
    }
    if port == EngineKind.qbittorrent.defaultPort {
      return .qbittorrent
    }
    return nil
  }

  /// Parses a full HTTP(S) URL while stripping and discarding any embedded password.
  public static func parseURL(
    _ rawInput: String
  ) -> Result<ParsedServerURL, ServerEndpointURLParseError> {
    let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .failure(.emptyURL)
    }
    guard let components = URLComponents(string: trimmed) else {
      return .failure(.invalidURL)
    }
    guard let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty else {
      return .failure(.invalidURL)
    }
    guard rawScheme == "http" || rawScheme == "https" else {
      return .failure(.unsupportedScheme(rawScheme))
    }

    // Reject backslashes in the authority segment to prevent userinfo/host confusion.
    if authoritySegment(of: trimmed)?.contains("\\") == true {
      return .failure(.invalidURL)
    }

    // Immediately strip userinfo so embedded passwords are never stored, returned, or logged.
    let hadCredentials =
      components.user != nil || components.password != nil || containsUserinfoSeparator(trimmed)
    let safeUsername = sanitizedUserinfoUsername(
      rawUser: components.user,
      percentEncodedUser: components.percentEncodedUser,
      hasPasswordComponent: components.password != nil
    )

    var sanitized = components
    sanitized.user = nil
    sanitized.password = nil

    guard let rawHost = sanitized.host, !rawHost.isEmpty else {
      return .failure(.emptyHost)
    }
    let bracketedHost: String
    if rawHost.contains(":") && !rawHost.hasPrefix("[") {
      bracketedHost = "[\(rawHost)]"
    } else {
      bracketedHost = rawHost
    }
    guard let normalizedHost = ServerEndpointNormalizer.normalizedHostForURL(bracketedHost) else {
      return .failure(.invalidURL)
    }

    let useHTTPS = rawScheme == "https"
    let hasExplicitPort = sanitized.port != nil
    let port: Int
    if let explicitPort = sanitized.port {
      guard (1...65535).contains(explicitPort) else {
        return .failure(.invalidPort)
      }
      port = explicitPort
    } else {
      port = useHTTPS ? 443 : 80
    }

    if sanitized.fragment != nil || trimmed.contains("#") {
      return .failure(.invalidBasePath)
    }

    let rawPath = sanitized.percentEncodedPath
    let rawQuery = sanitized.percentEncodedQuery
    if let rawQuery, !rawQuery.isEmpty {
      guard let queryItems = sanitized.queryItems else {
        return .failure(.invalidBasePath)
      }
      if queryItems.contains(where: { SensitiveTextRedactor.isSensitiveParamName($0.name) }) {
        return .failure(.sensitivePathOrQuery)
      }
    }

    let suggestedEngine = suggestEngine(path: rawPath, port: port)
    let hasQuery = rawQuery.map { !$0.isEmpty } ?? false
    let hasExplicitPath = !rawPath.isEmpty || hasQuery
    let effectivePath: String
    if rawPath.isEmpty {
      effectivePath = suggestedEngine?.defaultRPCPath ?? (hasQuery ? "" : "/")
    } else {
      effectivePath = rawPath
    }

    var combinedPath: String
    if effectivePath.isEmpty {
      combinedPath = ""
    } else {
      combinedPath = effectivePath.hasPrefix("/") ? effectivePath : "/\(effectivePath)"
    }
    if let rawQuery, !rawQuery.isEmpty {
      combinedPath += "?\(rawQuery)"
    }

    let validationEngine = suggestedEngine ?? .transmission
    do {
      _ = try ServerEndpointDraft.normalizedRPCPath(combinedPath, engine: validationEngine)
    } catch let error as ServerEndpointValidationError {
      if error == .embeddedCredentialsNotAllowed {
        return .failure(.sensitivePathOrQuery)
      }
      return .failure(.invalidBasePath)
    } catch {
      return .failure(.invalidBasePath)
    }

    return .success(
      ParsedServerURL(
        host: normalizedHost,
        port: port,
        basePath: combinedPath,
        hasExplicitPath: hasExplicitPath,
        useHTTPS: useHTTPS,
        suggestedEngine: suggestedEngine,
        strippedUserinfoUsername: safeUsername,
        hadStrippedCredentials: hadCredentials,
        hasExplicitPort: hasExplicitPort
      )
    )
  }

  /// Applies a parsed URL to `draft` without overwriting existing passwords or credential modes.
  public static func applyParsedURL(
    _ parsed: ParsedServerURL,
    to draft: inout ServerEndpointDraft
  ) {
    if let suggested = parsed.suggestedEngine {
      draft.engine = suggested
    }
    draft.useHTTPS = parsed.useHTTPS
    draft.host = parsed.host
    draft.portText = String(parsed.port)
    draft.explicitPort = parsed.hasExplicitPort ? parsed.port : nil

    if parsed.hasExplicitPath || parsed.suggestedEngine != nil {
      let pathWithoutQuery = parsed.basePath.prefix { $0 != "?" }
      if parsed.hasExplicitPath && !pathWithoutQuery.isEmpty {
        // Keep the pasted route verbatim until normalization/save so correcting
        // an inferred engine never leaves a generated qBittorrent /api/v2 suffix.
        draft.basePath = parsed.basePath
      } else {
        let normalizedPath =
          (try? ServerEndpointDraft.normalizedRPCPath(parsed.basePath, engine: draft.engine))
          ?? parsed.basePath
        draft.basePath = normalizedPath
      }
    } else {
      let trimmedExisting = draft.basePath.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedExisting.isEmpty {
        draft.basePath = draft.engine.defaultRPCPath
      }
    }

    if draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let username = parsed.strippedUserinfoUsername
    {
      draft.username = username
    }
  }

  /// Applies a lightweight endpoint preset while preserving host, name, engine, and credentials.
  public static func applyPreset(
    _ preset: ServerEndpointPreset,
    to draft: inout ServerEndpointDraft
  ) {
    switch preset {
    case .lanHTTP:
      draft.useHTTPS = false
      draft.portText = String(draft.engine.defaultPort)
      draft.basePath = draft.engine.defaultRPCPath
      draft.explicitPort = nil
    case .httpsReverseProxy:
      draft.useHTTPS = true
      draft.portText = "443"
      draft.basePath = draft.engine.defaultRPCPath
      draft.explicitPort = nil
    }
  }

  /// Copies non-secret metadata from a `ServerConnectionCandidate` into `draft`.
  public static func applyConnectionCandidate(
    _ candidate: ServerConnectionCandidate,
    to draft: inout ServerEndpointDraft
  ) {
    draft.name = candidate.name
    draft.engine = candidate.engine
    draft.host = candidate.host
    draft.portText = String(candidate.port)
    draft.basePath = candidate.rpcPath
    draft.useHTTPS = candidate.useHTTPS
    draft.explicitPort = nil
  }

  private static func authoritySegment(of rawURL: String) -> Substring? {
    guard let schemeRange = rawURL.range(of: "://") else { return nil }
    let afterScheme = rawURL[schemeRange.upperBound...]
    let authorityEnd =
      afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" })
      ?? afterScheme.endIndex
    return afterScheme[..<authorityEnd]
  }

  private static func containsUserinfoSeparator(_ rawURL: String) -> Bool {
    guard let authority = authoritySegment(of: rawURL) else { return false }
    return authority.contains("@")
  }

  private static func sanitizedUserinfoUsername(
    rawUser: String?,
    percentEncodedUser: String?,
    hasPasswordComponent: Bool
  ) -> String? {
    guard let rawUser else { return nil }
    let trimmedUser = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedUser.isEmpty else { return nil }
    if trimmedUser.contains(":")
      || trimmedUser.contains("\\")
      || (percentEncodedUser?.lowercased().contains("%3a") ?? false)
    {
      return nil
    }
    if trimmedUser.contains(where: { $0.isWhitespace || $0.isNewline })
      || trimmedUser.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    {
      return nil
    }
    if SensitiveTextRedactor.isSensitiveParamName(trimmedUser)
      || SensitiveTextRedactor.redactSensitiveText(trimmedUser) != trimmedUser
    {
      return nil
    }
    if !hasPasswordComponent && looksLikeBearerToken(trimmedUser) {
      return nil
    }
    return trimmedUser
  }

  private static func looksLikeBearerToken(_ candidate: String) -> Bool {
    guard candidate.count >= 24 else { return false }
    return candidate.allSatisfy { char in
      char.isASCII && (char.isLetter || char.isNumber || char == "_" || char == "-")
    }
  }
}
