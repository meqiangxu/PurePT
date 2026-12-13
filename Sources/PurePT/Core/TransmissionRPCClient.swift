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
  case encodingError(String)
  case decodingError(String)
  case networkError(String)
  case profileChanged

  var errorDescription: String? {
    switch self {
    case .invalidURL(let address):
      return L10n.format(
        "Invalid RPC URL for %@.",
        SensitiveTextRedactor.redactSensitiveText(address)
      )
    case .invalidArgument(let detail):
      return SensitiveTextRedactor.redactSensitiveText(detail)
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
        return L10n.format(
          "HTTP %lld: %@",
          code,
          SensitiveTextRedactor.redactSensitiveText(message)
        )
      }
      return L10n.format("Unexpected HTTP status %lld.", code)
    case .rpcError(let result):
      return L10n.format(
        "Transmission RPC error: %@",
        SensitiveTextRedactor.redactSensitiveText(result)
      )
    case .encodingError(let detail):
      return L10n.format(
        "Failed to encode RPC request: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .decodingError(let detail):
      return L10n.format(
        "Failed to parse RPC response: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .networkError(let detail):
      return SensitiveTextRedactor.redactSensitiveText(detail)
    case .profileChanged:
      return L10n.string("Server profile changed while the RPC request was in flight.")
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
  private var profileEpoch: UInt64 = 0
  private var coldStartCompletedEpoch: UInt64?
  private var activeColdStartHandshake: ColdStartHandshake?
  private var sessionRotationCount = 0
  private let transport: any RPCTransport
  private let onSessionIDRotated: (@Sendable (String) -> Void)?
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder

  init(
    profile: ServerProfile,
    transport: any RPCTransport = TransmissionRPCClient.defaultSession,
    onSessionIDRotated: (@Sendable (String) -> Void)? = nil
  ) {
    self.profile = profile
    self.transport = transport
    self.onSessionIDRotated = onSessionIDRotated
    self.encoder = JSONEncoder()
    self.decoder = JSONDecoder()
  }

  static let defaultResourceTimeoutInterval: TimeInterval = 120
  static let setLocationTimeoutInterval: TimeInterval = 60
  static let removeWithLocalDataTimeoutInterval: TimeInterval = 60

  static let defaultSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = defaultResourceTimeoutInterval
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  struct SessionSyncState: Equatable, Sendable {
    let sessionID: String?
    let rotationCount: Int
  }

  var currentSessionID: String? {
    sessionID
  }

  var sessionSyncState: SessionSyncState {
    SessionSyncState(sessionID: sessionID, rotationCount: sessionRotationCount)
  }

  var currentProfile: ServerProfile {
    profile
  }

  var currentProfileEpoch: UInt64 {
    profileEpoch
  }

  var sessionIDRotationCount: Int {
    sessionRotationCount
  }

  func updateProfile(_ newProfile: ServerProfile) {
    let connectionOrCredentialsChanged =
      profile.id != newProfile.id
      || profile.rpcURL != newProfile.rpcURL
      || profile.host != newProfile.host
      || profile.port != newProfile.port
      || profile.rpcPath != newProfile.rpcPath
      || profile.useHTTPS != newProfile.useHTTPS
      || profile.username != newProfile.username
      || profile.password != newProfile.password

    if connectionOrCredentialsChanged {
      profileEpoch &+= 1
      sessionID = nil
      coldStartCompletedEpoch = nil
      releaseColdStartHandshake()
    }
    profile = newProfile
  }

  func clearSessionID() {
    sessionID = nil
    coldStartCompletedEpoch = nil
    releaseColdStartHandshake()
  }

  // MARK: - Session Methods

  func getSession() async throws -> SessionConfig {
    try await send(
      method: "session-get", arguments: EmptyArguments(), responseType: SessionConfig.self)
  }

  static func validateSessionUpdate(_ updates: SessionUpdate) throws {
    if let down = updates.speedLimitDown, down < 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Download speed limit cannot be negative.")
      )
    }
    if updates.speedLimitDownEnabled == true, updates.speedLimitDown == 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled download speed limit must be at least 1 KB/s.")
      )
    }
    if let up = updates.speedLimitUp, up < 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Upload speed limit cannot be negative.")
      )
    }
    if updates.speedLimitUpEnabled == true, updates.speedLimitUp == 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled upload speed limit must be at least 1 KB/s.")
      )
    }
    if let altDown = updates.altSpeedDown {
      if altDown < 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Alt-speed download limit cannot be negative.")
        )
      }
      if altDown == 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Alt-speed download limit must be at least 1 KB/s.")
        )
      }
    }
    if let altUp = updates.altSpeedUp {
      if altUp < 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Alt-speed upload limit cannot be negative.")
        )
      }
      if altUp == 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Alt-speed upload limit must be at least 1 KB/s.")
        )
      }
    }
    if let begin = updates.altSpeedTimeBegin, !(0...1_439).contains(begin) {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Alt-speed start time must be between 0 and 1439 minutes.")
      )
    }
    if let end = updates.altSpeedTimeEnd, !(0...1_439).contains(end) {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Alt-speed end time must be between 0 and 1439 minutes.")
      )
    }
    if let dayMask = updates.altSpeedTimeDay, !(0...AltSpeedScheduleDays.allMask).contains(dayMask)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.format(
          "Alt-speed schedule day bitmask must be between 0 and %lld.",
          AltSpeedScheduleDays.allMask
        )
      )
    }
    if updates.altSpeedTimeEnabled == true,
      let dayMask = updates.altSpeedTimeDay,
      (dayMask & AltSpeedScheduleDays.allMask) == 0
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Select at least one active day when scheduled Turtle Mode is enabled.")
      )
    }
    if let downloadDir = updates.downloadDir {
      if downloadDir.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Download directory path cannot contain control or newline characters.")
        )
      }
      if downloadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Download directory cannot be empty.")
        )
      }
    }
    if let incompleteDir = updates.incompleteDir {
      if incompleteDir.contains(where: { $0 == "\0" || $0 == "\r" || $0 == "\n" }) {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Incomplete directory path cannot contain control or newline characters.")
        )
      }
      if updates.incompleteDirEnabled == true,
        incompleteDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Incomplete directory cannot be empty when incomplete folder is enabled.")
        )
      }
    }
    if let peerPort = updates.peerPort, !SessionUpdate.peerPortRange.contains(peerPort) {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Peer port must be between 1 and 65535.")
      )
    }
    if let globalLimit = updates.peerLimitGlobal,
      !SessionUpdate.peerLimitRange.contains(globalLimit)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Global peer limit must be between 1 and 65535.")
      )
    }
    if let perTorrentLimit = updates.peerLimitPerTorrent,
      !SessionUpdate.peerLimitRange.contains(perTorrentLimit)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Per-torrent peer limit must be between 1 and 65535.")
      )
    }
    if let downloadQueueSize = updates.downloadQueueSize {
      if !(0...SessionUpdate.maxQueueSize).contains(downloadQueueSize) {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Download queue size must be between 0 and 10000.")
        )
      }
      if updates.downloadQueueEnabled == true, downloadQueueSize == 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Enabled download queue size must be at least 1.")
        )
      }
    }
    if let seedQueueSize = updates.seedQueueSize {
      if !(0...SessionUpdate.maxQueueSize).contains(seedQueueSize) {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Seed queue size must be between 0 and 10000.")
        )
      }
      if updates.seedQueueEnabled == true, seedQueueSize == 0 {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Enabled seed queue size must be at least 1.")
        )
      }
    }
    if let cacheSizeMB = updates.cacheSizeMB,
      !SessionUpdate.cacheSizeMBRange.contains(cacheSizeMB)
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Disk cache size must be between 0 and 4096 MB.")
      )
    }
  }

  func setSession(_ updates: SessionUpdate) async throws {
    try Self.validateSessionUpdate(updates)
    var normalized = updates
    if let downloadDir = normalized.downloadDir {
      normalized.downloadDir = downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let incompleteDir = normalized.incompleteDir {
      normalized.incompleteDir = incompleteDir.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    _ = try await send(
      method: "session-set", arguments: normalized, responseType: EmptyResponse.self)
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
      throw TransmissionRPCError.invalidArgument(L10n.string("Path cannot be empty."))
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

  /// Fetches lightweight `id` + `files` lists for specific torrent IDs (e.g. collision checks).
  func getTorrentFileLists(ids: [Int]) async throws -> [Int: [TorrentFile]] {
    guard !ids.isEmpty else { return [:] }
    let args = TorrentGetArguments(target: .ids(ids), fields: ["id", "files"])
    let response = try await send(
      method: "torrent-get",
      arguments: args,
      responseType: TorrentFileListsResponse.self
    )
    var result: [Int: [TorrentFile]] = [:]
    result.reserveCapacity(response.torrents.count)
    for entry in response.torrents {
      result[entry.id] = entry.files ?? []
    }
    return result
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
    _ = try await send(
      method: "torrent-remove",
      arguments: args,
      responseType: EmptyResponse.self,
      timeout: deleteLocalData ? Self.removeWithLocalDataTimeoutInterval : 10
    )
  }

  func setFilesWanted(torrentID: Int, fileIndices: [Int], wanted: Bool) async throws {
    let normalized = try validateFileIndices(fileIndices)
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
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
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    let args = TorrentSetFilePriorityArguments(
      ids: [torrentID],
      priorityHigh: priority == .high ? normalized : nil,
      priorityNormal: priority == .normal ? normalized : nil,
      priorityLow: priority == .low ? normalized : nil
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  static func validateTorrentSeedingLimitsUpdate(_ update: TorrentSeedingLimitsUpdate) throws {
    if let ratioLimit = update.seedRatioLimit {
      guard ratioLimit.isFinite && ratioLimit >= 0 else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Seed ratio limit must be a non-negative finite number.")
        )
      }
    }
    if let idleLimit = update.seedIdleLimit {
      guard idleLimit > 0 else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Seed idle limit must be at least 1 minute.")
        )
      }
    }
  }

  func setTorrentSeedingLimits(ids: [Int], update: TorrentSeedingLimitsUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try Self.validateTorrentSeedingLimitsUpdate(update)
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
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let normalized = try validateOutgoingLabels(labels)
    let args = TorrentSetLabelsArguments(ids: ids, labels: normalized)
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func setLocation(ids: [Int], location: String, move: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Destination path cannot be empty."))
    }
    let args = TorrentSetLocationArguments(ids: ids, location: trimmed, move: move)
    _ = try await send(
      method: "torrent-set-location",
      arguments: args,
      responseType: EmptyResponse.self,
      timeout: Self.setLocationTimeoutInterval
    )
  }

  static func validateTorrentBandwidthUpdate(_ update: TorrentBandwidthUpdate) throws {
    if let downloadLimit = update.downloadLimit, downloadLimit < 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Download limit cannot be negative.")
      )
    }
    if let uploadLimit = update.uploadLimit, uploadLimit < 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Upload limit cannot be negative.")
      )
    }
    if update.downloadLimited == true, let downloadLimit = update.downloadLimit,
      downloadLimit <= 0
    {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled download limit must be at least 1 KB/s.")
      )
    }
    if update.uploadLimited == true, let uploadLimit = update.uploadLimit, uploadLimit <= 0 {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Enabled upload limit must be at least 1 KB/s.")
      )
    }
  }

  func setTorrentBandwidth(ids: [Int], update: TorrentBandwidthUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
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
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    _ = try await send(
      method: action.rawValue,
      arguments: TorrentIDsArguments(ids: ids),
      responseType: EmptyResponse.self
    )
  }

  static func validateTorrentTrackerUpdate(_ update: TorrentTrackerUpdate) throws {
    if update.hasMixedListAndLegacy {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Tracker list cannot be combined with add, remove, or replace actions.")
      )
    }
    if let trackerList = update.trackerList {
      try TrackerURLValidator.validateTrackerList(trackerList)
    }
    if let trackerAdd = update.trackerAdd {
      guard !trackerAdd.isEmpty else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Tracker add list cannot be empty.")
        )
      }
      for raw in trackerAdd {
        if case .failure(let error) = TrackerURLValidator.normalizeAndValidate(raw) {
          throw error
        }
      }
    }
    if let trackerRemove = update.trackerRemove {
      guard !trackerRemove.isEmpty else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Tracker remove IDs cannot be empty.")
        )
      }
      guard trackerRemove.allSatisfy({ $0 >= 0 }) else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Tracker IDs cannot be negative.")
        )
      }
    }
    if let trackerReplace = update.trackerReplace {
      guard !trackerReplace.isEmpty else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Tracker replace list cannot be empty.")
        )
      }
      for item in trackerReplace {
        guard item.id >= 0 else {
          throw TransmissionRPCError.invalidArgument(
            L10n.string("Tracker IDs cannot be negative.")
          )
        }
        if case .failure(let error) = TrackerURLValidator.normalizeAndValidate(item.announce) {
          throw error
        }
      }
    }
  }

  func setTorrentTrackers(ids: [Int], update: TorrentTrackerUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try Self.validateTorrentTrackerUpdate(update)
    guard update.hasAnyUpdate else { return }

    var normalizedAdd: [String]?
    if let trackerAdd = update.trackerAdd {
      var seen = Set<String>()
      var unique: [String] = []
      for raw in trackerAdd {
        if case .success(let normalized) = TrackerURLValidator.normalizeAndValidate(raw),
          seen.insert(normalized).inserted
        {
          unique.append(normalized)
        }
      }
      normalizedAdd = unique
    }

    let normalizedRemove = update.trackerRemove.map { Array(Set($0)).sorted() }

    var normalizedReplace: [TorrentTrackerReplacement]?
    if let trackerReplace = update.trackerReplace {
      normalizedReplace = trackerReplace.compactMap { item in
        if case .success(let normalized) = TrackerURLValidator.normalizeAndValidate(item.announce) {
          return TorrentTrackerReplacement(id: item.id, announce: normalized)
        }
        return nil
      }
    }

    let args = TorrentSetTrackersArguments(
      ids: ids,
      trackerAdd: normalizedAdd,
      trackerRemove: normalizedRemove,
      trackerReplace: normalizedReplace.map(TrackerReplacePairsEnvelope.init),
      trackerList: update.trackerList
    )
    _ = try await send(method: "torrent-set", arguments: args, responseType: EmptyResponse.self)
  }

  func updateTorrentTrackers(
    ids: [Int],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    if preferTrackerList, let trackerList {
      do {
        try await setTorrentTrackers(
          ids: ids,
          update: TorrentTrackerUpdate(trackerList: trackerList)
        )
        return
      } catch let error as TransmissionRPCError {
        guard case .rpcError = error, fallbackUpdate.hasLegacyMutations else {
          throw error
        }
        try await setTorrentTrackers(ids: ids, update: fallbackUpdate)
        return
      } catch let error as TrackerURLValidationError {
        guard fallbackUpdate.hasLegacyMutations else {
          throw error
        }
        try await setTorrentTrackers(ids: ids, update: fallbackUpdate)
        return
      }
    }
    if fallbackUpdate.hasLegacyMutations {
      try await setTorrentTrackers(ids: ids, update: fallbackUpdate)
    } else if let trackerList {
      try await setTorrentTrackers(
        ids: ids,
        update: TorrentTrackerUpdate(trackerList: trackerList)
      )
    }
  }

  private func validateFileIndices(_ indices: [Int]) throws -> [Int] {
    for index in indices where index < 0 {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be negative."))
    }
    return Array(Set(indices)).sorted()
  }

  private func validateOutgoingLabels(_ labels: [String]) throws -> [String] {
    var seenKeys = Set<String>()
    var normalized: [String] = []
    for raw in labels {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        throw TransmissionRPCError.invalidArgument(L10n.string("Label cannot be empty."))
      }
      guard !trimmed.contains(",") else {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Labels cannot contain commas.")
        )
      }
      let key = trimmed.lowercased()
      if seenKeys.insert(key).inserted {
        normalized.append(trimmed)
      }
    }
    return normalized
  }

  // MARK: - Core JSON-RPC + 409 Session-ID Handshake

  private struct RequestSnapshot: Sendable {
    let epoch: UInt64
    let url: URL
    let displayAddress: String
    let authHeader: String?
  }

  private enum ColdStartWaiterState {
    case cancelled
    case waiting(CheckedContinuation<Void, Never>)
  }

  private struct ColdStartHandshake {
    let id = UUID()
    let epoch: UInt64
    var waiters: [UUID: ColdStartWaiterState] = [:]
  }

  private func applyRotatedSessionID(
    _ newSessionID: String,
    sentSessionID: String?,
    expectedEpoch: UInt64
  ) -> String? {
    guard profileEpoch == expectedEpoch else { return nil }
    if sessionID == nil || sessionID == sentSessionID {
      let changed = sessionID != newSessionID
      sessionID = newSessionID
      if changed {
        sessionRotationCount += 1
        onSessionIDRotated?(newSessionID)
      }
    }
    return sessionID ?? newSessionID
  }

  private func waitForColdStartHandshake(handshakeID: UUID) async throws {
    try Task.checkCancellation()
    let waiterID = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard var handshake = activeColdStartHandshake, handshake.id == handshakeID else {
          continuation.resume()
          return
        }
        if case .cancelled = handshake.waiters.removeValue(forKey: waiterID) {
          activeColdStartHandshake = handshake
          continuation.resume()
          return
        }
        handshake.waiters[waiterID] = .waiting(continuation)
        activeColdStartHandshake = handshake
      }
    } onCancel: {
      Task {
        await self.cancelColdStartWaiter(waiterID, handshakeID: handshakeID)
      }
    }
    try Task.checkCancellation()
  }

  private func cancelColdStartWaiter(_ waiterID: UUID, handshakeID: UUID) {
    guard var handshake = activeColdStartHandshake, handshake.id == handshakeID else {
      return
    }
    switch handshake.waiters.removeValue(forKey: waiterID) {
    case .waiting(let continuation):
      activeColdStartHandshake = handshake
      continuation.resume()
    case .cancelled, nil:
      handshake.waiters[waiterID] = .cancelled
      activeColdStartHandshake = handshake
    }
  }

  private func releaseColdStartHandshake(forHandshakeID handshakeID: UUID? = nil) {
    guard let handshake = activeColdStartHandshake else { return }
    if let handshakeID, handshake.id != handshakeID {
      return
    }
    activeColdStartHandshake = nil
    for state in handshake.waiters.values {
      if case .waiting(let continuation) = state {
        continuation.resume()
      }
    }
  }

  private func send<Args: Encodable, Res: Decodable>(
    method: String,
    arguments: Args,
    responseType: Res.Type,
    timeout: TimeInterval = 10
  ) async throws -> Res {
    guard let url = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }
    let snapshot = RequestSnapshot(
      epoch: profileEpoch,
      url: url,
      displayAddress: profile.displayAddress,
      authHeader: profile.basicAuthHeaderValue
    )

    let rpcPayload = RPCRequestEnvelope(method: method, arguments: arguments)
    let bodyData: Data
    do {
      bodyData = try encoder.encode(rpcPayload)
    } catch {
      throw TransmissionRPCError.encodingError("\(method): \(error.localizedDescription)")
    }

    var leaderHandshakeID: UUID?
    defer {
      if let leaderHandshakeID {
        releaseColdStartHandshake(forHandshakeID: leaderHandshakeID)
      }
    }

    while sessionID == nil && coldStartCompletedEpoch != snapshot.epoch {
      guard let activeHandshake = activeColdStartHandshake, activeHandshake.epoch == snapshot.epoch
      else {
        let newHandshake = ColdStartHandshake(epoch: snapshot.epoch)
        activeColdStartHandshake = newHandshake
        leaderHandshakeID = newHandshake.id
        break
      }
      try await waitForColdStartHandshake(handshakeID: activeHandshake.id)
      guard profileEpoch == snapshot.epoch else {
        throw TransmissionRPCError.profileChanged
      }
    }

    let maxSessionRetries = 2
    for attempt in 0...maxSessionRetries {
      try Task.checkCancellation()
      guard profileEpoch == snapshot.epoch else {
        throw TransmissionRPCError.profileChanged
      }

      var request = URLRequest(url: snapshot.url)
      request.httpMethod = "POST"
      request.httpBody = bodyData
      request.timeoutInterval = timeout
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("application/json", forHTTPHeaderField: "Accept")

      let sentSessionID = self.sessionID
      if let sentSessionID, !sentSessionID.isEmpty {
        request.setValue(sentSessionID, forHTTPHeaderField: "X-Transmission-Session-Id")
      }
      if let authHeader = snapshot.authHeader {
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
      }

      let data: Data
      let response: URLResponse
      do {
        (data, response) = try await transport.data(for: request)
      } catch {
        if Self.isCancellationError(error) || Task.isCancelled {
          throw CancellationError()
        }
        throw mapNetworkError(error, displayAddress: snapshot.displayAddress)
      }

      guard let httpResponse = response as? HTTPURLResponse else {
        throw TransmissionRPCError.networkError(
          L10n.format("Received non-HTTP response from %@.", snapshot.displayAddress)
        )
      }

      switch httpResponse.statusCode {
      case 200...299:
        if profileEpoch == snapshot.epoch {
          coldStartCompletedEpoch = snapshot.epoch
        }
        if let handshakeID = leaderHandshakeID {
          leaderHandshakeID = nil
          releaseColdStartHandshake(forHandshakeID: handshakeID)
        }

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
        throw TransmissionRPCError.decodingError(
          L10n.format("Missing arguments payload in %@ response.", method)
        )

      case 409:
        guard profileEpoch == snapshot.epoch else {
          throw TransmissionRPCError.profileChanged
        }
        guard
          let newSessionID = httpResponse.value(forHTTPHeaderField: "X-Transmission-Session-Id"),
          !newSessionID.isEmpty
        else {
          throw TransmissionRPCError.missingSessionID
        }
        guard
          applyRotatedSessionID(
            newSessionID,
            sentSessionID: sentSessionID,
            expectedEpoch: snapshot.epoch
          ) != nil
        else {
          throw TransmissionRPCError.profileChanged
        }
        if let handshakeID = leaderHandshakeID {
          leaderHandshakeID = nil
          releaseColdStartHandshake(forHandshakeID: handshakeID)
        }
        if attempt == maxSessionRetries {
          throw TransmissionRPCError.httpError(
            statusCode: 409,
            message: L10n.string("Session handshake failed after retries.")
          )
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

    throw TransmissionRPCError.networkError(L10n.string("RPC request did not complete."))
  }

  private static func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError {
      return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
      return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
  }

  private func mapNetworkError(
    _ error: Error,
    displayAddress: String
  ) -> TransmissionRPCError {
    if let rpcError = error as? TransmissionRPCError {
      return rpcError
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      switch nsError.code {
      case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
        return .networkError(
          L10n.format(
            "Cannot connect to %@. Make sure transmission-daemon is running.",
            displayAddress
          )
        )
      case NSURLErrorTimedOut:
        return .networkError(L10n.format("Connection to %@ timed out.", displayAddress))
      case NSURLErrorNetworkConnectionLost:
        return .networkError(L10n.format("Connection to %@ was lost.", displayAddress))
      case NSURLErrorNotConnectedToInternet:
        return .networkError(L10n.string("Network appears to be offline."))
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

private struct TorrentFileListEntry: Decodable {
  let id: Int
  let files: [TorrentFile]?
}

private struct TorrentFileListsResponse: Decodable {
  let torrents: [TorrentFileListEntry]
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

private struct TrackerReplacePairsEnvelope: Encodable {
  let replacements: [TorrentTrackerReplacement]

  func encode(to encoder: Encoder) throws {
    var container = encoder.unkeyedContainer()
    for item in replacements {
      try container.encode(item.id)
      try container.encode(item.announce)
    }
  }
}

private struct TorrentSetTrackersArguments: Encodable {
  let ids: [Int]
  let trackerAdd: [String]?
  let trackerRemove: [Int]?
  let trackerReplace: TrackerReplacePairsEnvelope?
  let trackerList: String?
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
      L10n.string("Expected torrent-added or torrent-duplicate in torrent-add response.")
    )
  }
}
