import Foundation

#if canImport(Darwin)
  import Darwin
#endif

struct RemotePathMapping: Codable, Identifiable, Hashable, Sendable {
  var id: UUID
  var remotePrefix: String
  var localMountPrefix: String

  init(
    id: UUID = UUID(),
    remotePrefix: String,
    localMountPrefix: String
  ) {
    self.id = id
    self.remotePrefix = remotePrefix
    self.localMountPrefix = localMountPrefix
  }

  var isValid: Bool {
    LocalFilePathResolver.normalizePOSIXPath(remotePrefix, expandTilde: false) != nil
      && LocalFilePathResolver.normalizePOSIXPath(localMountPrefix, expandTilde: true) != nil
  }
}

struct ServerProfile: Codable, Identifiable, Hashable, Sendable {
  var id: UUID
  var name: String
  var host: String
  var port: Int
  var rpcPath: String
  var useHTTPS: Bool
  var username: String
  var password: String
  var downloadDirPresets: [String]
  var remotePathMappings: [RemotePathMapping]

  enum CodingKeys: String, CodingKey {
    case id
    case name
    case host
    case port
    case rpcPath
    case useHTTPS
    case username
    case downloadDirPresets
    case remotePathMappings
  }

  private enum LegacyCodingKeys: String, CodingKey {
    case password
  }

  init(
    id: UUID = UUID(),
    name: String,
    host: String = "127.0.0.1",
    port: Int = 9091,
    rpcPath: String = "/transmission/rpc",
    useHTTPS: Bool = false,
    username: String = "",
    password: String = "",
    downloadDirPresets: [String] = [],
    remotePathMappings: [RemotePathMapping] = []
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
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(Int.self, forKey: .port)
    rpcPath = try container.decode(String.self, forKey: .rpcPath)
    useHTTPS = try container.decode(Bool.self, forKey: .useHTTPS)
    username = try container.decode(String.self, forKey: .username)
    password = try legacyContainer.decodeIfPresent(String.self, forKey: .password) ?? ""
    downloadDirPresets =
      try container.decodeIfPresent([String].self, forKey: .downloadDirPresets) ?? []
    remotePathMappings =
      try container.decodeIfPresent([RemotePathMapping].self, forKey: .remotePathMappings) ?? []
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    try container.encode(host, forKey: .host)
    try container.encode(port, forKey: .port)
    try container.encode(rpcPath, forKey: .rpcPath)
    try container.encode(useHTTPS, forKey: .useHTTPS)
    try container.encode(username, forKey: .username)
    try container.encode(downloadDirPresets, forKey: .downloadDirPresets)
    try container.encode(remotePathMappings, forKey: .remotePathMappings)
  }

  var isLocal: Bool {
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

  var displayAddress: String {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedHost.hasPrefix("[") && !trimmedHost.hasSuffix("]")
      && trimmedHost.contains(":") && Self.parseIPv6Address(trimmedHost) != nil
    {
      return "[\(trimmedHost)]:\(port)"
    }
    return "\(trimmedHost):\(port)"
  }

  var rpcURL: URL? {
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
      components.path = "/transmission/rpc"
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

  var normalizedEndpointKey: String {
    let normalizedHost =
      Self.normalizedHostForURL(host)?.lowercased()
      ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let trimmedPath = rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedPath: String
    if trimmedPath.isEmpty {
      normalizedPath = "/transmission/rpc"
    } else if trimmedPath.hasPrefix("/") {
      normalizedPath = trimmedPath
    } else {
      normalizedPath = "/\(trimmedPath)"
    }
    let scheme = useHTTPS ? "https" : "http"
    return "\(scheme)://\(normalizedHost):\(port)\(normalizedPath)"
  }

  func matchesEndpoint(of other: ServerProfile) -> Bool {
    normalizedEndpointKey == other.normalizedEndpointKey
  }

  var basicAuthHeaderValue: String? {
    guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let credentials = "\(username):\(password)"
    guard let data = credentials.data(using: .utf8) else { return nil }
    return "Basic \(data.base64EncodedString())"
  }

  static var defaultLocal: ServerProfile {
    let downloadsPath =
      FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
      ?? "\(NSHomeDirectory())/Downloads"
    return ServerProfile(
      id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
      name: "Local Mac",
      host: "127.0.0.1",
      port: 9091,
      rpcPath: "/transmission/rpc",
      useHTTPS: false,
      username: "",
      password: "",
      downloadDirPresets: [downloadsPath]
    )
  }

  static var sampleRemoteTemplate: ServerProfile {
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
