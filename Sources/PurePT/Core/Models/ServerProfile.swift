import Foundation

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
    LocalFilePathResolver.normalizePOSIXPath(remotePrefix) != nil
      && LocalFilePathResolver.normalizePOSIXPath(localMountPrefix) != nil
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
    let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1"
  }

  var displayAddress: String {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(trimmedHost):\(port)"
  }

  var rpcURL: URL? {
    let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedHost.isEmpty, (1...65535).contains(port) else { return nil }

    var components = URLComponents()
    components.scheme = useHTTPS ? "https" : "http"
    components.host = trimmedHost
    components.port = port

    let trimmedPath = rpcPath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedPath.isEmpty {
      components.path = "/transmission/rpc"
    } else if trimmedPath.hasPrefix("/") {
      components.path = trimmedPath
    } else {
      components.path = "/\(trimmedPath)"
    }

    return components.url
  }

  var basicAuthHeaderValue: String? {
    guard !username.isEmpty || !password.isEmpty else { return nil }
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
