import Foundation

protocol RPCTransport: Sendable {
  func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: RPCTransport {}

enum TransmissionRPCError: LocalizedError, Equatable, Sendable {
  case invalidURL(String)
  case invalidArgument(String)
  case unauthorized
  case forbidden
  case missingSessionID
  case httpError(statusCode: Int, message: String?)
  case rpcError(result: String)
  case decodingError(String)
  case networkError(String)

  var errorDescription: String? {
    switch self {
    case .invalidURL(let address):
      return L10n.format("Invalid RPC URL for %@.", address)
    case .invalidArgument(let detail):
      return detail
    case .unauthorized:
      return L10n.string(
        "Authentication failed (HTTP 401). Check your RPC username and password in Settings."
      )
    case .forbidden:
      return L10n.string(
        "Access forbidden (HTTP 403). Check Transmission's rpc-whitelist configuration."
      )
    case .missingSessionID:
      return L10n.string(
        "Daemon returned HTTP 409 without an X-Transmission-Session-Id header."
      )
    case .httpError(let code, let message):
      if let message, !message.isEmpty {
        return L10n.format("HTTP %lld: %@", code, message)
      }
      return L10n.format("Unexpected HTTP status %lld.", code)
    case .rpcError(let result):
      return L10n.format("Transmission RPC error: %@", result)
    case .decodingError(let detail):
      return L10n.format("Failed to parse RPC response: %@", detail)
    case .networkError(let detail):
      return detail
    }
  }
}

enum TorrentQueryTarget: Equatable, Sendable {
  case all
  case ids([Int])
  case recentlyActive
}

struct TorrentDeltaResponse: Equatable, Sendable {
  let torrents: [Torrent]
  let removedIDs: [Int]
}

actor TransmissionRPCClient {
  static let inspectorStaticFileFields: [String] = ["files"]
  static let inspectorFileStatFields: [String] = ["fileStats"]
  static let inspectorFileFields: [String] = [
    "files",
    "fileStats",
  ]

  static let standardTorrentFields: [String] = [
    "id",
    "name",
    "status",
    "percentDone",
    "totalSize",
    "leftUntilDone",
    "rateDownload",
    "rateUpload",
    "uploadRatio",
    "uploadedEver",
    "downloadedEver",
    "eta",
    "error",
    "errorString",
    "downloadDir",
    "addedDate",
    "trackerStats",
    "labels",
    "hashString",
    "isPrivate",
    "sizeWhenDone",
    "recheckProgress",
    "peersConnected",
    "peersSendingToUs",
    "peersGettingFromUs",
    "secondsSeeding",
    "secondsDownloading",
    "doneDate",
    "activityDate",
    "seedRatioLimit",
    "seedRatioMode",
    "seedIdleLimit",
    "seedIdleMode",
    "downloadLimit",
    "downloadLimited",
    "uploadLimit",
    "uploadLimited",
    "honorsSessionLimits",
    "bandwidthPriority",
    "queuePosition",
  ]

  private var profile: ServerProfile
  private var sessionID: String?
  private let transport: any RPCTransport
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder

  init(profile: ServerProfile, transport: any RPCTransport = TransmissionRPCClient.defaultSession) {
    self.profile = profile
    self.transport = transport
    self.encoder = JSONEncoder()
    self.decoder = JSONDecoder()
  }

  static var defaultSession: URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 30
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }

  var currentSessionID: String? {
    sessionID
  }

  var currentProfile: ServerProfile {
    profile
  }

  func updateProfile(_ newProfile: ServerProfile) {
    if profile.rpcURL != newProfile.rpcURL || profile.username != newProfile.username
      || profile.password != newProfile.password
    {
      sessionID = nil
    }
    profile = newProfile
  }

  func clearSessionID() {
    sessionID = nil
  }

  // MARK: - Session Methods

  func getSession() async throws -> SessionConfig {
    try await send(
      method: "session-get", arguments: EmptyArguments(), responseType: SessionConfig.self)
  }

  func setSession(_ updates: SessionUpdate) async throws {
    if let down = updates.speedLimitDown, down < 0 {
      throw TransmissionRPCError.invalidArgument("Download speed limit cannot be negative.")
    }
    if let up = updates.speedLimitUp, up < 0 {
      throw TransmissionRPCError.invalidArgument("Upload speed limit cannot be negative.")
    }
    if let altDown = updates.altSpeedDown, altDown < 0 {
      throw TransmissionRPCError.invalidArgument("Alt-speed download limit cannot be negative.")
    }
    if let altUp = updates.altSpeedUp, altUp < 0 {
      throw TransmissionRPCError.invalidArgument("Alt-speed upload limit cannot be negative.")
    }
    if let begin = updates.altSpeedTimeBegin, !(0...1_439).contains(begin) {
      throw TransmissionRPCError.invalidArgument(
        "Alt-speed start time must be between 0 and 1439 minutes.")
    }
    if let end = updates.altSpeedTimeEnd, !(0...1_439).contains(end) {
      throw TransmissionRPCError.invalidArgument(
        "Alt-speed end time must be between 0 and 1439 minutes.")
    }
    if let dayMask = updates.altSpeedTimeDay, !(0...AltSpeedScheduleDays.allMask).contains(dayMask)
    {
      throw TransmissionRPCError.invalidArgument(
        "Alt-speed schedule day bitmask must be between 0 and \(AltSpeedScheduleDays.allMask).")
    }
    _ = try await send(method: "session-set", arguments: updates, responseType: EmptyResponse.self)
  }

  func enforcePTSafeMode() async throws {
    try await setSession(.ptSafeMode)
  }

  func getSessionStats() async throws -> SessionStats {
    try await send(
      method: "session-stats", arguments: EmptyArguments(), responseType: SessionStats.self)
  }

  func portTest() async throws -> Bool {
    let response = try await send(
      method: "port-test",
      arguments: EmptyArguments(),
      responseType: PortTestResponse.self,
      timeout: 20
    )
    return response.portIsOpen
  }

  func getFreeSpace(path: String) async throws -> FreeSpaceResult {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Path cannot be empty.")
    }
    let result = try await send(
      method: "free-space",
      arguments: FreeSpaceArguments(path: trimmed),
      responseType: FreeSpaceResult.self
    )
    if result.path.isEmpty {
      return FreeSpaceResult(
        path: trimmed, sizeBytes: result.sizeBytes, totalSize: result.totalSize)
    }
    return result
  }

  // MARK: - Torrent Methods

  func getTorrents(
    ids: [Int]? = nil,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> [Torrent] {
    let target: TorrentQueryTarget = ids.map(TorrentQueryTarget.ids) ?? .all
    let delta = try await getTorrentDelta(
      target: target,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
      includePeers: includePeers,
      includePieces: includePieces
    )
    return delta.torrents
  }

  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    try await getTorrentDelta(target: .recentlyActive)
  }

  func getTorrentDelta(
    target: TorrentQueryTarget = .all,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> TorrentDeltaResponse {
    var fields = Self.standardTorrentFields
    let shouldIncludeFileStats = includeFileStats ?? includeFiles
    if includeFiles {
      fields.append(contentsOf: Self.inspectorStaticFileFields)
    }
    if shouldIncludeFileStats {
      fields.append(contentsOf: Self.inspectorFileStatFields)
    }
    if includePeers {
      fields.append("peers")
    }
    if includePieces {
      fields.append(contentsOf: ["pieces", "pieceCount", "pieceSize"])
    }
    let args = TorrentGetArguments(target: target, fields: fields)
    let response = try await send(
      method: "torrent-get", arguments: args, responseType: TorrentGetResponse.self)
    return TorrentDeltaResponse(
      torrents: response.torrents,
      removedIDs: response.removed ?? []
    )
  }

  func addTorrent(
    metainfoBase64: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = [],
    filesUnwanted: [Int] = []
  ) async throws -> AddTorrentResult {
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedLabels = try validateOutgoingLabels(labels)
    let normalizedUnwanted = try validateFileIndices(filesUnwanted)
    let args = TorrentAddArguments(
      metainfo: metainfoBase64,
      filename: nil,
      downloadDir: (trimmedDir?.isEmpty == false) ? trimmedDir : nil,
      paused: paused,
      labels: normalizedLabels.isEmpty ? nil : normalizedLabels,
      filesUnwanted: normalizedUnwanted.isEmpty ? nil : normalizedUnwanted
    )
    let response = try await send(
      method: "torrent-add",
      arguments: args,
      responseType: TorrentAddResponse.self,
      timeout: 30
    )
    return try response.toResult()
  }

  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = []
  ) async throws -> AddTorrentResult {
    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedLabels = try validateOutgoingLabels(labels)
    let args = TorrentAddArguments(
      metainfo: nil,
      filename: filenameOrMagnet.trimmingCharacters(in: .whitespacesAndNewlines),
      downloadDir: (trimmedDir?.isEmpty == false) ? trimmedDir : nil,
      paused: paused,
      labels: normalizedLabels.isEmpty ? nil : normalizedLabels,
      filesUnwanted: nil
    )
    let response = try await send(
      method: "torrent-add",
      arguments: args,
      responseType: TorrentAddResponse.self,
      timeout: 30
    )
    return try response.toResult()
  }

  func startTorrents(ids: [Int]?) async throws {
    _ = try await send(
      method: "torrent-start", arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self)
  }

  func stopTorrents(ids: [Int]?) async throws {
    _ = try await send(
      method: "torrent-stop", arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self)
  }

  func verifyTorrents(ids: [Int]) async throws {
    _ = try await send(
      method: "torrent-verify", arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self)
  }

  func reannounceTorrents(ids: [Int]) async throws {
    _ = try await send(
      method: "torrent-reannounce", arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self)
  }

  func removeTorrents(ids: [Int], deleteLocalData: Bool) async throws {
    let args = TorrentRemoveArguments(ids: ids, deleteLocalData: deleteLocalData)
    _ = try await send(method: "torrent-remove", arguments: args, responseType: EmptyResponse.self)
  }

  func setFilesWanted(torrentID: Int, fileIndices: [Int], wanted: Bool) async throws {
    let normalized = try validateFileIndices(fileIndices)
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument("File indices cannot be empty.")
    }
    let args = TorrentSetFilesArguments(
      ids: [torrentID],
      filesWanted: wanted ? normalized : nil,
      filesUnwanted: wanted ? nil : normalized
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func setFilesPriority(
    torrentID: Int,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    let normalized = try validateFileIndices(fileIndices)
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument("File indices cannot be empty.")
    }
    let args = TorrentSetFilePriorityArguments(
      ids: [torrentID],
      priorityHigh: priority == .high ? normalized : nil,
      priorityNormal: priority == .normal ? normalized : nil,
      priorityLow: priority == .low ? normalized : nil
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func setTorrentSeedingLimits(ids: [Int], update: TorrentSeedingLimitsUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")
    }
    guard update.hasAnyUpdate else { return }
    let args = TorrentSetSeedingLimitsArguments(
      ids: ids,
      seedRatioMode: update.seedRatioMode?.rawValue,
      seedRatioLimit: update.seedRatioLimit,
      seedIdleMode: update.seedIdleMode?.rawValue,
      seedIdleLimit: update.seedIdleLimit
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func setTorrentLabels(ids: [Int], labels: [String]) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")
    }
    let normalized = try validateOutgoingLabels(labels)
    let args = TorrentSetLabelsArguments(ids: ids, labels: normalized)
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func setLocation(ids: [Int], location: String, move: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Destination path cannot be empty.")
    }
    let args = TorrentSetLocationArguments(ids: ids, location: trimmed, move: move)
    _ = try await send(
      method: "torrent-set-location",
      arguments: args,
      responseType: EmptyResponse.self,
      timeout: 60
    )
  }

  static func validateTorrentBandwidthUpdate(_ update: TorrentBandwidthUpdate) throws {
    if let downloadLimit = update.downloadLimit, downloadLimit < 0 {
      throw TransmissionRPCError.invalidArgument("Download limit cannot be negative.")
    }
    if let uploadLimit = update.uploadLimit, uploadLimit < 0 {
      throw TransmissionRPCError.invalidArgument("Upload limit cannot be negative.")
    }
    if update.downloadLimited == true, (update.downloadLimit ?? 0) <= 0 {
      throw TransmissionRPCError.invalidArgument(
        "Enabled download limit must be at least 1 KB/s.")
    }
    if update.uploadLimited == true, (update.uploadLimit ?? 0) <= 0 {
      throw TransmissionRPCError.invalidArgument(
        "Enabled upload limit must be at least 1 KB/s.")
    }
  }

  func setTorrentBandwidth(ids: [Int], update: TorrentBandwidthUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")
    }
    try Self.validateTorrentBandwidthUpdate(update)
    guard update.hasAnyUpdate else { return }
    let args = TorrentSetBandwidthArguments(
      ids: ids,
      downloadLimited: update.downloadLimited,
      downloadLimit: update.downloadLimit,
      uploadLimited: update.uploadLimited,
      uploadLimit: update.uploadLimit,
      honorsSessionLimits: update.honorsSessionLimits,
      bandwidthPriority: update.bandwidthPriority?.rawValue
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func moveTorrentQueue(ids: [Int], action: TorrentQueueAction) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument("Torrent IDs cannot be empty.")
    }
    _ = try await send(
      method: action.rawValue,
      arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self
    )
  }

  private func validateFileIndices(_ indices: [Int]) throws -> [Int] {
    for index in indices where index < 0 {
      throw TransmissionRPCError.invalidArgument("File indices cannot be negative.")
    }
    return Array(Set(indices)).sorted()
  }

  private func validateOutgoingLabels(_ labels: [String]) throws -> [String] {
    var seenKeys = Set<String>()
    var normalized: [String] = []
    for raw in labels {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw TransmissionRPCError.invalidArgument("Label cannot be empty.")
      }
      guard !trimmed.contains(",") else {
        throw TransmissionRPCError.invalidArgument("Labels cannot contain commas.")
      }
      let key = trimmed.lowercased()
      if seenKeys.insert(key).inserted {
        normalized.append(trimmed)
      }
    }
    return normalized
  }

  // MARK: - Core JSON-RPC + 409 Session-ID Handshake

  private func send<Args: Encodable, Res: Decodable>(
    method: String,
    arguments: Args,
    responseType: Res.Type,
    timeout: TimeInterval = 10
  ) async throws -> Res {
    guard let url = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }

    let rpcPayload = RPCRequestEnvelope(method: method, arguments: arguments)
    let bodyData: Data
    do {
      bodyData = try encoder.encode(rpcPayload)
    } catch {
      throw TransmissionRPCError.decodingError(
        "Failed to encode \(method) request: \(error.localizedDescription)")
    }

    let maxSessionRetries = 2
    for attempt in 0...maxSessionRetries {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.httpBody = bodyData
      request.timeoutInterval = timeout
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("application/json", forHTTPHeaderField: "Accept")

      if let sessionID, !sessionID.isEmpty {
        request.setValue(sessionID, forHTTPHeaderField: "X-Transmission-Session-Id")
      }
      if let authHeader = profile.basicAuthHeaderValue {
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
      }

      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await transport.data(for: request)
      } catch {
        throw mapNetworkError(error)
      }

      guard let httpResponse = response as? HTTPURLResponse else {
        throw TransmissionRPCError.networkError(
          "Received non-HTTP response from \(profile.displayAddress).")
      }

      switch httpResponse.statusCode {
      case 200...299:
        let envelope: RPCResponseEnvelope<Res>
        do {
          envelope = try decoder.decode(RPCResponseEnvelope<Res>.self, from: data)
        } catch {
          throw TransmissionRPCError.decodingError("\(method): \(error.localizedDescription)")
        }

        guard envelope.result == "success" else {
          throw TransmissionRPCError.rpcError(result: envelope.result)
        }

        if let arguments = envelope.arguments {
          return arguments
        }
        if let empty = EmptyResponse() as? Res {
          return empty
        }
        throw TransmissionRPCError.decodingError("Missing arguments payload in \(method) response.")

      case 409:
        guard
          let newSessionID = httpResponse.value(forHTTPHeaderField: "X-Transmission-Session-Id"),
          !newSessionID.isEmpty
        else {
          throw TransmissionRPCError.missingSessionID
        }
        self.sessionID = newSessionID
        if attempt == maxSessionRetries {
          throw TransmissionRPCError.httpError(
            statusCode: 409, message: "Session handshake failed after retries.")
        }
        continue

      case 401:
        throw TransmissionRPCError.unauthorized

      case 403:
        throw TransmissionRPCError.forbidden

      default:
        let snippet = String(data: data, encoding: .utf8)?
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .prefix(200)
        throw TransmissionRPCError.httpError(
          statusCode: httpResponse.statusCode,
          message: snippet.map(String.init)
        )
      }
    }

    throw TransmissionRPCError.networkError("RPC request did not complete.")
  }

  private func mapNetworkError(_ error: Error) -> TransmissionRPCError {
    if let rpcError = error as? TransmissionRPCError {
      return rpcError
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      switch nsError.code {
      case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
        return .networkError(
          "Cannot connect to \(profile.displayAddress). Make sure transmission-daemon is running.")
      case NSURLErrorTimedOut:
        return .networkError("Connection to \(profile.displayAddress) timed out.")
      case NSURLErrorNetworkConnectionLost:
        return .networkError("Connection to \(profile.displayAddress) was lost.")
      case NSURLErrorNotConnectedToInternet:
        return .networkError("Network appears to be offline.")
      default:
        return .networkError(nsError.localizedDescription)
      }
    }
    return .networkError(error.localizedDescription)
  }
}

// MARK: - Private RPC Envelopes

private struct RPCRequestEnvelope<Arguments: Encodable>: Encodable {
  let method: String
  let arguments: Arguments
}

private struct RPCResponseEnvelope<Arguments: Decodable>: Decodable {
  let result: String
  let arguments: Arguments?

  private enum CodingKeys: String, CodingKey {
    case result
    case arguments
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let result = try container.decode(String.self, forKey: .result)
    self.result = result
    guard result == "success" else {
      self.arguments = nil
      return
    }
    self.arguments = try container.decodeIfPresent(Arguments.self, forKey: .arguments)
  }
}

private struct EmptyArguments: Encodable {}
private struct EmptyResponse: Decodable {}

private struct PortTestResponse: Decodable {
  let portIsOpen: Bool

  private enum CodingKeys: String, CodingKey {
    case portIsOpen = "port-is-open"
    case portIsOpenSnake = "port_is_open"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let open = try c.decodeIfPresent(Bool.self, forKey: .portIsOpen) {
      self.portIsOpen = open
    } else if let open = try c.decodeIfPresent(Bool.self, forKey: .portIsOpenSnake) {
      self.portIsOpen = open
    } else {
      throw DecodingError.keyNotFound(
        CodingKeys.portIsOpen,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "Expected port-is-open boolean in port-test response."
        )
      )
    }
  }
}

private struct FreeSpaceArguments: Encodable {
  let path: String
}

private struct TorrentGetArguments: Encodable {
  let target: TorrentQueryTarget
  let fields: [String]

  enum CodingKeys: String, CodingKey {
    case ids
    case fields
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch target {
    case .all:
      break
    case .ids(let list):
      try container.encode(list, forKey: .ids)
    case .recentlyActive:
      try container.encode("recently-active", forKey: .ids)
    }
    try container.encode(fields, forKey: .fields)
  }
}

private struct TorrentGetResponse: Decodable {
  let torrents: [Torrent]
  let removed: [Int]?
}

private struct TorrentIDsArguments: Encodable {
  let ids: [Int]?
}

private struct TorrentRemoveArguments: Encodable {
  let ids: [Int]
  let deleteLocalData: Bool

  enum CodingKeys: String, CodingKey {
    case ids
    case deleteLocalData = "delete-local-data"
  }
}

private struct TorrentSetFilesArguments: Encodable {
  let ids: [Int]
  let filesWanted: [Int]?
  let filesUnwanted: [Int]?

  enum CodingKeys: String, CodingKey {
    case ids
    case filesWanted = "files-wanted"
    case filesUnwanted = "files-unwanted"
  }
}

private struct TorrentSetFilePriorityArguments: Encodable {
  let ids: [Int]
  let priorityHigh: [Int]?
  let priorityNormal: [Int]?
  let priorityLow: [Int]?

  enum CodingKeys: String, CodingKey {
    case ids
    case priorityHigh = "priority-high"
    case priorityNormal = "priority-normal"
    case priorityLow = "priority-low"
  }
}

struct TorrentSeedingLimitsUpdate: Equatable, Sendable {
  var seedRatioMode: SeedLimitMode?
  var seedRatioLimit: Double?
  var seedIdleMode: SeedLimitMode?
  var seedIdleLimit: Int?

  var hasAnyUpdate: Bool {
    seedRatioMode != nil || seedRatioLimit != nil || seedIdleMode != nil || seedIdleLimit != nil
  }
}

private struct TorrentSetSeedingLimitsArguments: Encodable {
  let ids: [Int]
  let seedRatioMode: Int?
  let seedRatioLimit: Double?
  let seedIdleMode: Int?
  let seedIdleLimit: Int?
}

private struct TorrentSetLabelsArguments: Encodable {
  let ids: [Int]
  let labels: [String]
}

private struct TorrentSetLocationArguments: Encodable {
  let ids: [Int]
  let location: String
  let move: Bool
}

struct TorrentBandwidthUpdate: Equatable, Sendable {
  var downloadLimited: Bool?
  var downloadLimit: Int?
  var uploadLimited: Bool?
  var uploadLimit: Int?
  var honorsSessionLimits: Bool?
  var bandwidthPriority: TorrentBandwidthPriority?

  var hasAnyUpdate: Bool {
    downloadLimited != nil || downloadLimit != nil || uploadLimited != nil
      || uploadLimit != nil || honorsSessionLimits != nil || bandwidthPriority != nil
  }
}

private struct TorrentSetBandwidthArguments: Encodable {
  let ids: [Int]
  let downloadLimited: Bool?
  let downloadLimit: Int?
  let uploadLimited: Bool?
  let uploadLimit: Int?
  let honorsSessionLimits: Bool?
  let bandwidthPriority: Int?
}

private struct TorrentAddArguments: Encodable {
  let metainfo: String?
  let filename: String?
  let downloadDir: String?
  let paused: Bool
  let labels: [String]?
  let filesUnwanted: [Int]?

  enum CodingKeys: String, CodingKey {
    case metainfo
    case filename
    case downloadDir = "download-dir"
    case paused
    case labels
    case filesUnwanted = "files-unwanted"
  }
}

private struct TorrentAddResponse: Decodable {
  struct Entry: Decodable {
    let id: Int
    let name: String
    let hashString: String
  }

  let torrentAdded: Entry?
  let torrentDuplicate: Entry?

  enum CodingKeys: String, CodingKey {
    case torrentAdded = "torrent-added"
    case torrentDuplicate = "torrent-duplicate"
  }

  func toResult() throws -> AddTorrentResult {
    if let added = torrentAdded {
      return AddTorrentResult(
        id: added.id, name: added.name, hashString: added.hashString, isDuplicate: false)
    }
    if let dup = torrentDuplicate {
      return AddTorrentResult(
        id: dup.id, name: dup.name, hashString: dup.hashString, isDuplicate: true)
    }
    throw TransmissionRPCError.decodingError(
      "Expected torrent-added or torrent-duplicate in torrent-add response.")
  }
}
