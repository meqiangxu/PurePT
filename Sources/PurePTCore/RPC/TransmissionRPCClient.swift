import Foundation

/// Abstraction over HTTP transport used by `TransmissionRPCClient`.
public protocol RPCTransport: Sendable {
  /// Executes an HTTP `URLRequest` and returns the response payload and metadata.
  func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: RPCTransport {}

/// Errors raised during Transmission JSON-RPC requests and response decoding.
public enum TransmissionRPCError: LocalizedError, Equatable, Sendable {
  /// Server profile could not produce a valid RPC URL.
  case invalidURL(String)
  /// Caller supplied invalid RPC parameters before network dispatch.
  case invalidArgument(String)
  /// Server rejected credentials with HTTP 401.
  case unauthorized
  /// Server rejected the client with HTTP 403.
  case forbidden
  /// Server returned HTTP 409 without an `X-Transmission-Session-Id` header.
  case missingSessionID
  /// Server returned an unexpected HTTP status code.
  case httpError(statusCode: Int, message: String?)
  /// Transmission returned a non-`"success"` JSON-RPC `result` string.
  case rpcError(result: String)
  /// Request payload encoding failed.
  case encodingError(String)
  /// Response payload decoding failed.
  case decodingError(String)
  /// Network transport failed.
  case networkError(String)
  /// Active server profile changed while the RPC request was in flight.
  case profileChanged
  /// Torrent was added in a stopped state, but requested file selection could not be applied.
  case addedTorrentFileSelectionFailed(name: String, detail: String)

  /// Localized, passkey-redacted description of the RPC error.
  public var errorDescription: String? {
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
    case .addedTorrentFileSelectionFailed(let name, let detail):
      return L10n.format(
        "Added \"%@\" stopped, but could not apply file selection: %@. "
          + "Review the torrent's files before starting it.",
        SensitiveTextRedactor.redactSensitiveText(name),
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }
}

/// Scope of torrents requested in a `torrent-get` RPC call.
public enum TorrentQueryTarget: Equatable, Sendable {
  /// Fetch all torrents on the daemon.
  case all
  /// Fetch only the specified canonical torrent identifiers.
  case ids([TorrentID])
  /// Fetch only torrents modified or removed since the last daemon tick.
  case recentlyActive
}

/// Response returned by `TransmissionRPCClient.getTorrentDelta`.
public struct TorrentDeltaResponse: Equatable, Sendable {
  /// Torrents returned by the query.
  public let torrents: [Torrent]
  /// Canonical IDs of torrents reported removed by `recently-active`.
  public let removedIDs: [TorrentID]
  /// True when Transmission numeric IDs collided or shifted unexpectedly during delta sync.
  public let hasUnresolvedIdentityChanges: Bool
  /// Optional bundled session stats when the backend returns stats alongside torrent deltas.
  public let sessionStats: SessionStats?

  // Some backends synthesize numeric defaults for missing bundled stats.
  struct RateAvailability: Equatable, Sendable {
    var download = false
    var upload = false
  }

  var rateAvailability = RateAvailability(download: true, upload: true)

  /// Creates a `TorrentDeltaResponse`.
  public init(
    torrents: [Torrent],
    removedIDs: [TorrentID],
    hasUnresolvedIdentityChanges: Bool = false,
    sessionStats: SessionStats? = nil
  ) {
    self.torrents = torrents
    self.removedIDs = removedIDs
    self.hasUnresolvedIdentityChanges = hasUnresolvedIdentityChanges
    self.sessionStats = sessionStats
  }
}

/// Thread-safe JSON-RPC client for Transmission daemons with 409 handshake and ID mapping.
public actor TransmissionRPCClient: TorrentBackend {
  /// Daemon engine kind implemented by this client.
  public nonisolated var engineKind: EngineKind { .transmission }
  /// Minimal `files` field list for inspector queries.
  public static let inspectorStaticFileFields: [String] = ["files"]
  /// Minimal `fileStats` field list for inspector queries.
  public static let inspectorFileStatFields: [String] = ["fileStats"]
  /// Combined static and dynamic file fields for inspector queries.
  public static let inspectorFileFields: [String] = [
    "files",
    "fileStats",
  ]

  /// Standard fields requested for torrent list and delta polling.
  public static let standardTorrentFields: [String] = [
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

  /// Lightweight field list (12 fields) for background fleet overview and search polling.
  public static let fleetSummaryTorrentFields: [String] = [
    "id",
    "hashString",
    "name",
    "status",
    "percentDone",
    "totalSize",
    "rateDownload",
    "rateUpload",
    "error",
    "errorString",
    "trackerStats",
    "labels",
  ]

  /// Compact field list for cross-server browsing without file lists, peers, or piece maps.
  public static let fleetBrowserTorrentFields: [String] =
    fleetSummaryTorrentFields + [
      "downloadDir",
      "uploadRatio",
      "secondsSeeding",
      "isPrivate",
      "addedDate",
      "uploadedEver",
      "downloadedEver",
      "leftUntilDone",
      "sizeWhenDone",
      "peersConnected",
    ]

  private var profile: ServerProfile
  private var sessionID: String?
  private var profileEpoch: UInt64 = 0
  private var coldStartCompletedEpoch: UInt64?
  private var activeColdStartHandshake: ColdStartHandshake?
  private var sessionRotationCount = 0
  private var sessionGeneration: UInt64 = 0
  private var numericIDByTorrentID: [TorrentID: Int] = [:]
  private var torrentIDByNumericID: [Int: TorrentID] = [:]
  private let transport: any RPCTransport
  private let onSessionIDRotated: (@Sendable (String) -> Void)?
  private let encoder: JSONEncoder
  private let decoder: JSONDecoder

  /// Creates an RPC client bound to `profile` and an optional custom `transport`.
  public init(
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

  /// Default HTTP resource timeout in seconds.
  public static let defaultResourceTimeoutInterval: TimeInterval = 120
  /// Timeout in seconds for `torrent-set-location` moves.
  public static let setLocationTimeoutInterval: TimeInterval = 60
  /// Timeout in seconds for `torrent-remove` when deleting local data.
  public static let removeWithLocalDataTimeoutInterval: TimeInterval = 60

  /// Shared ephemeral `URLSession` configured for local and remote Transmission daemons.
  public static let defaultSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = defaultResourceTimeoutInterval
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  /// Snapshot of the current Transmission session ID and 409 rotation count.
  public typealias SessionSyncState = BackendSessionSyncState

  /// Currently cached `X-Transmission-Session-Id` value, if any.
  public var currentSessionID: String? {
    sessionID
  }

  /// Current session ID and rotation count snapshot.
  public var sessionSyncState: SessionSyncState {
    SessionSyncState(sessionID: sessionID, rotationCount: sessionRotationCount)
  }

  /// Active server profile used for outgoing RPC requests.
  public var currentProfile: ServerProfile {
    profile
  }

  /// Monotonically incremented epoch bumped whenever connection or credential fields change.
  public var currentProfileEpoch: UInt64 {
    profileEpoch
  }

  /// Number of times `X-Transmission-Session-Id` rotated due to HTTP 409 responses.
  public var sessionIDRotationCount: Int {
    sessionRotationCount
  }

  /// Returns the cached backend-local Transmission numeric ID for `torrentID`, if known.
  public func cachedTransmissionID(for torrentID: TorrentID) -> Int? {
    numericIDByTorrentID[torrentID]
  }

  /// Returns the cached canonical `TorrentID` for a Transmission numeric ID, if known.
  public func cachedTorrentID(for transmissionID: Int) -> TorrentID? {
    torrentIDByNumericID[transmissionID]
  }

  /// Registers or updates the bijection between `torrentID` and a Transmission numeric ID.
  public func registerTorrentIDMapping(torrentID: TorrentID, transmissionID: Int) {
    guard !torrentID.rawValue.isEmpty else { return }
    if let oldTxID = numericIDByTorrentID[torrentID], oldTxID != transmissionID {
      if torrentIDByNumericID[oldTxID] == torrentID {
        torrentIDByNumericID.removeValue(forKey: oldTxID)
      }
    }
    if let oldTorrentID = torrentIDByNumericID[transmissionID], oldTorrentID != torrentID {
      if numericIDByTorrentID[oldTorrentID] == transmissionID {
        numericIDByTorrentID.removeValue(forKey: oldTorrentID)
      }
    }
    numericIDByTorrentID[torrentID] = transmissionID
    torrentIDByNumericID[transmissionID] = torrentID
  }

  /// Clears all cached `TorrentID <-> Int` backend mappings.
  public func clearTorrentIDMappings() {
    numericIDByTorrentID.removeAll()
    torrentIDByNumericID.removeAll()
  }

  /// Updates the active server profile, invalidating session state and ID maps when needed.
  public func updateProfile(_ newProfile: ServerProfile) {
    let connectionOrCredentialsChanged =
      profile.id != newProfile.id
      || profile.engine != newProfile.engine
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
      sessionGeneration &+= 1
      coldStartCompletedEpoch = nil
      clearTorrentIDMappings()
      releaseColdStartHandshake()
    }
    profile = newProfile
  }

  /// Clears the cached Transmission session ID and backend numeric ID mappings.
  public func clearSessionID() {
    sessionID = nil
    sessionGeneration &+= 1
    coldStartCompletedEpoch = nil
    clearTorrentIDMappings()
    releaseColdStartHandshake()
  }

  /// Clears cached session credentials and backend-local mappings.
  public func clearSession() {
    clearSessionID()
  }

  // MARK: - Session Methods

  /// Fetches daemon session configuration via `session-get`.
  public func getSession() async throws -> SessionConfig {
    try await getSession(timeout: 10)
  }

  /// Fetches daemon session configuration via `session-get` with a custom timeout.
  public func getSession(timeout: TimeInterval) async throws -> SessionConfig {
    try await send(
      method: "session-get",
      arguments: EmptyArguments(),
      responseType: SessionConfig.self,
      timeout: timeout
    )
  }

  /// Validates a `SessionUpdate` payload before dispatching `session-set`.
  public static func validateSessionUpdate(_ updates: SessionUpdate) throws {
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
    if let diskCacheAutomatic = updates.diskCacheAutomatic {
      if diskCacheAutomatic, updates.cacheSizeMB != nil {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Cannot specify a disk cache size when automatic disk cache is enabled.")
        )
      }
      if !diskCacheAutomatic, updates.cacheSizeMB == nil {
        throw TransmissionRPCError.invalidArgument(
          L10n.string("Disk cache size is required when disabling automatic disk cache.")
        )
      }
    }
  }

  /// Applies validated session configuration updates via `session-set`.
  public func setSession(_ updates: SessionUpdate) async throws {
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

  /// Disables DHT, PEX, and LPD on the daemon to enforce PT Safe Mode.
  public func enforcePTSafeMode() async throws {
    try await enforcePTSafeMode(timeout: 10)
  }

  /// Disables DHT, PEX, and LPD on the daemon with a custom request timeout.
  public func enforcePTSafeMode(timeout: TimeInterval) async throws {
    _ = try await send(
      method: "session-set",
      arguments: SessionUpdate.ptSafeMode,
      responseType: EmptyResponse.self,
      timeout: timeout
    )
  }

  /// Fetches global daemon transfer and count statistics via `session-stats`.
  public func getSessionStats() async throws -> SessionStats {
    try await getSessionStats(timeout: 10)
  }

  /// Fetches global daemon transfer and count statistics via `session-stats` with a custom timeout.
  public func getSessionStats(timeout: TimeInterval) async throws -> SessionStats {
    try await send(
      method: "session-stats",
      arguments: EmptyArguments(),
      responseType: SessionStats.self,
      timeout: timeout
    )
  }

  /// Runs Transmission's `port-test` check and returns whether the peer port is reachable.
  public func portTest() async throws -> Bool {
    let response = try await send(
      method: "port-test",
      arguments: EmptyArguments(),
      responseType: PortTestResponse.self,
      timeout: 20
    )
    return response.portIsOpen
  }

  /// Queries available free disk space on the daemon host for `path`.
  public func getFreeSpace(path: String) async throws -> FreeSpaceResult {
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

  /// Fetches all torrents or a specific subset identified by canonical `TorrentID` values.
  public func getTorrents(
    ids: [TorrentID]? = nil,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> [Torrent] {
    let target: TorrentQueryTarget = ids.map(TorrentQueryTarget.ids) ?? .all
    let canRetryOnRotation = ids?.allSatisfy { $0.fallbackTransmissionID == nil } ?? true
    let maxStaleSessionRetries = canRetryOnRotation ? 2 : 0
    for attempt in 0...maxStaleSessionRetries {
      let delta = try await getTorrentDelta(
        target: target,
        includeFiles: includeFiles,
        includeFileStats: includeFileStats,
        includePeers: includePeers,
        includePieces: includePieces
      )
      if !delta.hasUnresolvedIdentityChanges {
        return delta.torrents
      }
      if attempt == maxStaleSessionRetries {
        throw TransmissionRPCError.networkError(
          "Session rotated while fetching torrents. Please try again."
        )
      }
    }
    throw TransmissionRPCError.networkError(
      "Session rotated while fetching torrents. Please try again."
    )
  }

  /// Queries `recently-active` torrents and resolves removed numeric IDs to `TorrentID`.
  public func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse {
    try await getTorrentDelta(target: .recentlyActive)
  }

  /// Fetches lightweight torrent summaries for background fleet monitoring without mutating
  /// numeric torrent ID maps.
  public func getFleetTorrentSummaries(
    timeout: TimeInterval = 8
  ) async throws -> [FleetTorrentSummary] {
    let response = try await send(
      method: "torrent-get",
      responseType: TorrentGetResponse.self,
      timeout: timeout
    ) {
      TorrentGetArguments(target: .all, fields: Self.fleetSummaryTorrentFields)
    }
    return response.torrents.map(FleetTorrentSummary.init(torrent:))
  }

  /// Fetches session stats and compact cross-server browser summaries without file lists.
  public func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    async let stats = getSessionStats(timeout: timeout)
    async let summariesResponse = send(
      method: "torrent-get",
      responseType: TorrentGetResponse.self,
      timeout: timeout
    ) {
      TorrentGetArguments(target: .all, fields: Self.fleetBrowserTorrentFields)
    }
    let resolvedStats = try await stats
    let resolvedSummaries = try await summariesResponse.torrents.map(
      FleetTorrentSummary.init(torrent:)
    )
    return FleetPollTelemetry(stats: resolvedStats, summaries: resolvedSummaries)
  }

  /// Executes `torrent-get` for `target`, updating backend-local ID maps.
  public func getTorrentDelta(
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
    let expectedEpoch = profileEpoch
    let rpcResponse = try await sendWithSessionMatch(
      method: "torrent-get",
      responseType: TorrentGetResponse.self
    ) {
      let wireTarget = try resolveWireTarget(target)
      return TorrentGetArguments(target: wireTarget, fields: fields)
    }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard rpcResponse.sessionMatchedCurrent else {
      return TorrentDeltaResponse(
        torrents: [],
        removedIDs: [],
        hasUnresolvedIdentityChanges: true
      )
    }
    let response = rpcResponse.value

    switch target {
    case .all:
      clearTorrentIDMappings()
      for torrent in response.torrents {
        if let txID = torrent.transmissionID {
          registerTorrentIDMapping(torrentID: torrent.id, transmissionID: txID)
        }
      }
      return TorrentDeltaResponse(
        torrents: response.torrents,
        removedIDs: [],
        hasUnresolvedIdentityChanges: false
      )

    case .ids:
      for torrent in response.torrents {
        if let txID = torrent.transmissionID {
          registerTorrentIDMapping(torrentID: torrent.id, transmissionID: txID)
        }
      }
      return TorrentDeltaResponse(
        torrents: response.torrents,
        removedIDs: [],
        hasUnresolvedIdentityChanges: false
      )

    case .recentlyActive:
      let rawRemoved = response.removed ?? []
      let removedNumSet = Set(rawRemoved)
      var resolvedRemovedIDs: [TorrentID] = []
      resolvedRemovedIDs.reserveCapacity(rawRemoved.count)

      for numID in rawRemoved {
        if let mappedTorrentID = torrentIDByNumericID.removeValue(forKey: numID) {
          if numericIDByTorrentID[mappedTorrentID] == numID {
            numericIDByTorrentID.removeValue(forKey: mappedTorrentID)
          }
          resolvedRemovedIDs.append(mappedTorrentID)
        } else {
          resolvedRemovedIDs.append(.fallback(transmissionID: numID))
        }
      }

      var hasUnresolvedIdentityChanges = false
      for torrent in response.torrents {
        guard let txID = torrent.transmissionID else { continue }
        if let existingTorrentID = torrentIDByNumericID[txID],
          existingTorrentID != torrent.id,
          !removedNumSet.contains(txID)
        {
          hasUnresolvedIdentityChanges = true
          if numericIDByTorrentID[existingTorrentID] == txID {
            numericIDByTorrentID.removeValue(forKey: existingTorrentID)
          }
        }
        if let existingTxID = numericIDByTorrentID[torrent.id],
          existingTxID != txID,
          !removedNumSet.contains(existingTxID)
        {
          hasUnresolvedIdentityChanges = true
          if torrentIDByNumericID[existingTxID] == torrent.id {
            torrentIDByNumericID.removeValue(forKey: existingTxID)
          }
        }
        registerTorrentIDMapping(torrentID: torrent.id, transmissionID: txID)
      }

      return TorrentDeltaResponse(
        torrents: response.torrents,
        removedIDs: resolvedRemovedIDs,
        hasUnresolvedIdentityChanges: hasUnresolvedIdentityChanges
      )
    }
  }

  /// Fetches lightweight `id` + `hashString` + `files` lists for collision checks.
  public func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]] {
    guard !ids.isEmpty else { return [:] }
    let expectedEpoch = profileEpoch
    let rpcResponse = try await sendWithSessionMatch(
      method: "torrent-get",
      responseType: TorrentFileListsResponse.self
    ) {
      let wireIDs = try resolveWireIDs(ids)
      return TorrentGetArguments(target: .ids(wireIDs), fields: ["id", "hashString", "files"])
    }
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard rpcResponse.sessionMatchedCurrent else {
      return [:]
    }
    let response = rpcResponse.value
    var result: [TorrentID: [TorrentFile]] = [:]
    result.reserveCapacity(response.torrents.count)
    for entry in response.torrents {
      let resolvedID: TorrentID
      if let rawHash = entry.hashString, let canonical = TorrentID(validating: rawHash) {
        resolvedID = canonical
        registerTorrentIDMapping(torrentID: canonical, transmissionID: entry.id)
      } else if let mapped = torrentIDByNumericID[entry.id] {
        resolvedID = mapped
      } else {
        resolvedID = .fallback(transmissionID: entry.id)
      }
      result[resolvedID] = entry.files ?? []
    }
    return result
  }

  /// Fetches daemon-side `torrentFile` paths for read-only metadata discovery.
  public func getTorrentFilePaths(
    ids: [TorrentID],
    expectedEpoch: UInt64? = nil
  ) async throws -> [TorrentID: String] {
    guard !ids.isEmpty else { return [:] }
    let activeEpoch = expectedEpoch ?? profileEpoch
    guard profileEpoch == activeEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let rpcResponse = try await sendWithSessionMatch(
      method: "torrent-get",
      responseType: TorrentFilePathsResponse.self
    ) {
      let wireIDs = try resolveWireIDs(ids)
      return TorrentGetArguments(
        target: .ids(wireIDs),
        fields: ["id", "hashString", "torrentFile"]
      )
    }
    guard profileEpoch == activeEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    guard rpcResponse.sessionMatchedCurrent else {
      return [:]
    }
    var result: [TorrentID: String] = [:]
    result.reserveCapacity(rpcResponse.value.torrents.count)
    for entry in rpcResponse.value.torrents {
      guard let rawHash = entry.hashString,
        let canonical = TorrentID(validating: rawHash),
        canonical.isCanonicalInfoHash,
        let path = entry.torrentFile?.trimmingCharacters(in: .whitespacesAndNewlines),
        !path.isEmpty
      else {
        continue
      }
      registerTorrentIDMapping(torrentID: canonical, transmissionID: entry.id)
      result[canonical] = path
    }
    return result
  }

  /// Adds a torrent from base64-encoded `.torrent` metainfo and registers its ID mapping.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = [],
    filesUnwanted: [Int] = [],
    canSubmit: TorrentAddCheck? = nil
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
    let expectedEpoch = profileEpoch
    let rpcResponse = try await sendWithSessionMatch(
      method: "torrent-add",
      responseType: TorrentAddResponse.self,
      timeout: 30,
      canSubmit: canSubmit
    ) {
      args
    }
    return try finalizeAddTorrent(rpcResponse, expectedEpoch: expectedEpoch)
  }

  /// Adds a torrent from a magnet URI or remote file path and registers its ID mapping.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = [],
    canSubmit: TorrentAddCheck? = nil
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
    let expectedEpoch = profileEpoch
    let rpcResponse = try await sendWithSessionMatch(
      method: "torrent-add",
      responseType: TorrentAddResponse.self,
      timeout: 30,
      canSubmit: canSubmit
    ) {
      args
    }
    return try finalizeAddTorrent(rpcResponse, expectedEpoch: expectedEpoch)
  }

  private func finalizeAddTorrent(
    _ rpcResponse: SessionCheckedResponse<TorrentAddResponse>,
    expectedEpoch: UInt64
  ) throws -> AddTorrentResult {
    guard profileEpoch == expectedEpoch else {
      throw TransmissionRPCError.profileChanged
    }
    let result = try rpcResponse.value.toResult()
    if rpcResponse.sessionMatchedCurrent {
      registerTorrentIDMapping(torrentID: result.id, transmissionID: result.transmissionID)
    } else if !result.id.isCanonicalInfoHash {
      throw TransmissionRPCError.decodingError(
        "Session rotated before torrent-add completed without a canonical infohash."
      )
    }
    return result
  }

  /// Starts the specified torrents (or all torrents when `ids` is `nil`).
  public func startTorrents(ids: [TorrentID]?) async throws {
    _ = try await send(method: "torrent-start", responseType: EmptyResponse.self) {
      TorrentIDsArguments(ids: try ids.map(resolveWireIDs))
    }
  }

  /// Stops the specified torrents (or all torrents when `ids` is `nil`).
  public func stopTorrents(ids: [TorrentID]?) async throws {
    _ = try await send(method: "torrent-stop", responseType: EmptyResponse.self) {
      TorrentIDsArguments(ids: try ids.map(resolveWireIDs))
    }
  }

  /// Verifies local data for the specified torrents.
  public func verifyTorrents(ids: [TorrentID]) async throws {
    _ = try await send(method: "torrent-verify", responseType: EmptyResponse.self) {
      TorrentIDsArguments(ids: try resolveWireIDs(ids))
    }
  }

  /// Requests an immediate tracker reannounce for the specified torrents.
  public func reannounceTorrents(ids: [TorrentID]) async throws {
    _ = try await send(method: "torrent-reannounce", responseType: EmptyResponse.self) {
      TorrentIDsArguments(ids: try resolveWireIDs(ids))
    }
  }

  /// Removes the specified torrents from the daemon, optionally deleting local data.
  public func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws {
    _ = try await send(
      method: "torrent-remove",
      responseType: EmptyResponse.self,
      timeout: deleteLocalData ? Self.removeWithLocalDataTimeoutInterval : 10
    ) {
      TorrentRemoveArguments(ids: try resolveWireIDs(ids), deleteLocalData: deleteLocalData)
    }
  }

  /// Updates wanted/unwanted selection for file indices inside `torrentID`.
  public func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws {
    let normalized = try validateFileIndices(fileIndices)
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetFilesArguments(
        ids: try resolveWireIDs([torrentID]),
        filesWanted: wanted ? normalized : nil,
        filesUnwanted: wanted ? nil : normalized
      )
    }
  }

  /// Updates download priority for file indices inside `torrentID`.
  public func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws {
    let normalized = try validateFileIndices(fileIndices)
    guard !normalized.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("File indices cannot be empty."))
    }
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetFilePriorityArguments(
        ids: try resolveWireIDs([torrentID]),
        priorityHigh: priority == .high ? normalized : nil,
        priorityNormal: priority == .normal ? normalized : nil,
        priorityLow: priority == .low ? normalized : nil
      )
    }
  }

  /// Validates per-torrent seeding ratio and idle limits before sending `torrent-set`.
  public static func validateTorrentSeedingLimitsUpdate(
    _ update: TorrentSeedingLimitsUpdate
  ) throws {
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

  /// Updates per-torrent ratio and idle seeding limits for `ids`.
  public func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try Self.validateTorrentSeedingLimitsUpdate(update)
    guard update.hasAnyUpdate else { return }
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetSeedingLimitsArguments(
        ids: try resolveWireIDs(ids),
        seedRatioMode: update.seedRatioMode?.rawValue,
        seedRatioLimit: update.seedRatioLimit,
        seedIdleMode: update.seedIdleMode?.rawValue,
        seedIdleLimit: update.seedIdleLimit
      )
    }
  }

  /// Replaces the label list for the specified torrents.
  public func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let normalized = try validateOutgoingLabels(labels)
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetLabelsArguments(ids: try resolveWireIDs(ids), labels: normalized)
    }
  }

  /// Relocates or re-points the download directory for the specified torrents.
  public func setLocation(ids: [TorrentID], location: String, move: Bool) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Destination path cannot be empty."))
    }
    _ = try await send(
      method: "torrent-set-location",
      responseType: EmptyResponse.self,
      timeout: Self.setLocationTimeoutInterval
    ) {
      TorrentSetLocationArguments(ids: try resolveWireIDs(ids), location: trimmed, move: move)
    }
  }

  /// Validates per-torrent bandwidth limit overrides before sending `torrent-set`.
  public static func validateTorrentBandwidthUpdate(_ update: TorrentBandwidthUpdate) throws {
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

  /// Applies per-torrent bandwidth limits and priority settings to `ids`.
  public func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    try Self.validateTorrentBandwidthUpdate(update)
    guard update.hasAnyUpdate else { return }
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetBandwidthArguments(
        ids: try resolveWireIDs(ids),
        downloadLimited: update.downloadLimited,
        downloadLimit: update.downloadLimit,
        uploadLimited: update.uploadLimited,
        uploadLimit: update.uploadLimit,
        honorsSessionLimits: update.honorsSessionLimits,
        bandwidthPriority: update.bandwidthPriority?.rawValue
      )
    }
  }

  /// Reorders the specified torrents in the daemon queue.
  public func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws {
    guard !ids.isEmpty else {
      throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
    }
    _ = try await send(method: action.rawValue, responseType: EmptyResponse.self) {
      TorrentIDsArguments(ids: try resolveWireIDs(ids))
    }
  }

  /// Validates tracker list or legacy add/remove/replace mutations before sending `torrent-set`.
  public static func validateTorrentTrackerUpdate(_ update: TorrentTrackerUpdate) throws {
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

  /// Applies tracker list or add/remove/replace mutations for `ids`.
  public func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws {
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

    let trackerReplacePairs = normalizedReplace.map(TrackerReplacePairsEnvelope.init)
    let trackerList = update.trackerList
    _ = try await send(method: "torrent-set", responseType: EmptyResponse.self) {
      TorrentSetTrackersArguments(
        ids: try resolveWireIDs(ids),
        trackerAdd: normalizedAdd,
        trackerRemove: normalizedRemove,
        trackerReplace: trackerReplacePairs,
        trackerList: trackerList
      )
    }
  }

  /// Updates trackers on `ids`, falling back from `trackerList` to legacy actions if unsupported.
  public func updateTorrentTrackers(
    ids: [TorrentID],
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

  private func resolveWireTarget(_ target: TorrentQueryTarget) throws -> WireTorrentQueryTarget {
    switch target {
    case .all:
      return .all
    case .ids(let ids):
      return .ids(try resolveWireIDs(ids))
    case .recentlyActive:
      return .recentlyActive
    }
  }

  private func resolveWireIDs(_ ids: [TorrentID]) throws -> [TransmissionWireTorrentID] {
    try ids.map { torrentID in
      if let txID = numericIDByTorrentID[torrentID] {
        return .numeric(txID)
      }
      if let fallbackTxID = torrentID.fallbackTransmissionID {
        return .numeric(fallbackTxID)
      }
      if torrentID.isCanonicalInfoHash {
        return .hash(torrentID.rawValue)
      }
      if torrentID.rawValue.isEmpty {
        throw TransmissionRPCError.invalidArgument(L10n.string("Torrent IDs cannot be empty."))
      }
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Torrent identifiers must be a valid infohash or active numeric ID.")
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
      if changed {
        // Daemon restart or session rotation invalidates Transmission numeric IDs.
        clearTorrentIDMappings()
      }
      sessionID = newSessionID
      if changed {
        sessionRotationCount += 1
        sessionGeneration &+= 1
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

  private func encodeEnvelope<Args: Encodable>(method: String, arguments: Args) throws -> Data {
    let rpcPayload = RPCRequestEnvelope(method: method, arguments: arguments)
    do {
      return try encoder.encode(rpcPayload)
    } catch {
      throw TransmissionRPCError.encodingError("\(method): \(error.localizedDescription)")
    }
  }

  private func send<Args: Encodable, Res: Decodable>(
    method: String,
    arguments: Args,
    responseType: Res.Type,
    timeout: TimeInterval = 10,
    canSubmit: TorrentAddCheck? = nil
  ) async throws -> Res {
    try await send(
      method: method, responseType: responseType, timeout: timeout, canSubmit: canSubmit
    ) {
      arguments
    }
  }

  // Tests can switch profiles at RPC entry without suspending between validation and dispatch.
  var beforeSendForTesting: (@Sendable (isolated TransmissionRPCClient, String) -> Void)?

  private func validateBoundProfile() throws {
    try BackendProfileBinding.current?.validate(
      for: self,
      currentProfileID: profile.id,
      currentEpoch: profileEpoch
    )
  }

  private struct SessionCheckedResponse<Res> {
    let value: Res
    let sessionMatchedCurrent: Bool
  }

  private func send<Args: Encodable, Res: Decodable>(
    method: String,
    responseType: Res.Type,
    timeout: TimeInterval = 10,
    canSubmit: TorrentAddCheck? = nil,
    makeArguments: () throws -> Args
  ) async throws -> Res {
    try await sendWithSessionMatch(
      method: method,
      responseType: responseType,
      timeout: timeout,
      canSubmit: canSubmit,
      makeArguments: makeArguments
    ).value
  }

  private func sendWithSessionMatch<Args: Encodable, Res: Decodable>(
    method: String,
    responseType: Res.Type,
    timeout: TimeInterval = 10,
    canSubmit: TorrentAddCheck? = nil,
    makeArguments: () throws -> Args
  ) async throws -> SessionCheckedResponse<Res> {
    beforeSendForTesting?(self, method)
    try validateBoundProfile()
    guard let url = profile.rpcURL else {
      throw TransmissionRPCError.invalidURL(profile.displayAddress)
    }
    let snapshot = RequestSnapshot(
      epoch: profileEpoch,
      url: url,
      displayAddress: profile.displayAddress,
      authHeader: profile.basicAuthHeaderValue
    )

    var bodyData = try encodeEnvelope(method: method, arguments: try makeArguments())
    var encodedRotationCount = sessionRotationCount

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
      if let canSubmit, !(await canSubmit()) { throw CancellationError() }
      if let allowed = BackendProfileBinding.submissionAllowed, !(await allowed()) {
        throw TransmissionRPCError.profileChanged
      }
      try Task.checkCancellation()
      guard profileEpoch == snapshot.epoch else {
        throw TransmissionRPCError.profileChanged
      }
      try BackendProfileBinding.validateConfirmedSession(for: self, state: sessionSyncState)
      if encodedRotationCount != sessionRotationCount {
        bodyData = try encodeEnvelope(method: method, arguments: try makeArguments())
        encodedRotationCount = sessionRotationCount
      }

      var request = URLRequest(url: snapshot.url)
      request.httpMethod = "POST"
      request.httpBody = bodyData
      request.timeoutInterval = (timeout.isFinite && timeout > 0) ? timeout : 10
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("application/json", forHTTPHeaderField: "Accept")

      let sentSessionID = self.sessionID
      let sentRotationCount = self.sessionRotationCount
      let sentSessionGeneration = self.sessionGeneration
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
        guard profileEpoch == snapshot.epoch else {
          throw TransmissionRPCError.profileChanged
        }
        throw mapNetworkError(error, displayAddress: snapshot.displayAddress)
      }

      guard profileEpoch == snapshot.epoch else {
        throw TransmissionRPCError.profileChanged
      }

      guard let httpResponse = response as? HTTPURLResponse else {
        throw TransmissionRPCError.networkError(
          L10n.format("Received non-HTTP response from %@.", snapshot.displayAddress)
        )
      }

      switch httpResponse.statusCode {
      case 200...299:
        let sessionMatchedCurrent =
          sentSessionGeneration == sessionGeneration
          && sentRotationCount == sessionRotationCount
          && sentSessionID == sessionID
        if profileEpoch == snapshot.epoch && sessionMatchedCurrent {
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
          return SessionCheckedResponse(
            value: arguments,
            sessionMatchedCurrent: sessionMatchedCurrent
          )
        }
        if let empty = EmptyResponse() as? Res {
          return SessionCheckedResponse(
            value: empty,
            sessionMatchedCurrent: sessionMatchedCurrent
          )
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
      NetworkErrorObservation.current?.record(urlErrorCode: nsError.code)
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
        return .networkError(
          SensitiveTextRedactor.redactSensitiveText(nsError.localizedDescription))
      }
    }
    return .networkError(SensitiveTextRedactor.redactSensitiveText(error.localizedDescription))
  }
}

// MARK: - Task-local Network Error Observation

/// Captures the underlying `NSURLError` code across RPC client mapping without altering
/// `TransmissionRPCError.networkError(String)` localization or enum shape.
public enum NetworkErrorObservation: Sendable {
  /// Thread-safe holder recording the most recent `NSURLError` code observed in a task.
  public final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCode: Int?

    /// Creates an empty observation box.
    public init() {}

    /// Records an `NSURLError` code.
    public func record(urlErrorCode: Int) {
      lock.lock()
      recordedCode = urlErrorCode
      lock.unlock()
    }

    /// The last recorded `NSURLError` code, if any.
    public var lastURLErrorCode: Int? {
      lock.lock()
      defer { lock.unlock() }
      return recordedCode
    }
  }

  /// Task-local box populated by `TransmissionRPCClient` and `QBittorrentBackend`.
  @TaskLocal public static var current: Box?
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

private enum TransmissionWireTorrentID: Encodable, Sendable {
  case numeric(Int)
  case hash(String)

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .numeric(let value):
      try container.encode(value)
    case .hash(let value):
      try container.encode(value)
    }
  }
}

private enum WireTorrentQueryTarget: Sendable {
  case all
  case ids([TransmissionWireTorrentID])
  case recentlyActive
}

private struct TorrentGetArguments: Encodable {
  let target: WireTorrentQueryTarget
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
  let hashString: String?
  let files: [TorrentFile]?
}

private struct TorrentFileListsResponse: Decodable {
  let torrents: [TorrentFileListEntry]
}

private struct TorrentIDsArguments: Encodable {
  let ids: [TransmissionWireTorrentID]?
}

private struct TorrentRemoveArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
  let deleteLocalData: Bool

  enum CodingKeys: String, CodingKey {
    case ids
    case deleteLocalData = "delete-local-data"
  }
}

private struct TorrentSetFilesArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
  let filesWanted: [Int]?
  let filesUnwanted: [Int]?

  enum CodingKeys: String, CodingKey {
    case ids
    case filesWanted = "files-wanted"
    case filesUnwanted = "files-unwanted"
  }
}

private struct TorrentSetFilePriorityArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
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

/// Partial update payload for per-torrent share ratio and idle seeding limits.
public struct TorrentSeedingLimitsUpdate: Equatable, Sendable {
  /// Updated share ratio limit mode.
  public var seedRatioMode: SeedLimitMode?
  /// Updated share ratio threshold.
  public var seedRatioLimit: Double?
  /// Updated idle seeding limit mode.
  public var seedIdleMode: SeedLimitMode?
  /// Updated idle seeding timeout in minutes.
  public var seedIdleLimit: Int?

  /// Creates a per-torrent seeding limits update.
  public init(
    seedRatioMode: SeedLimitMode? = nil,
    seedRatioLimit: Double? = nil,
    seedIdleMode: SeedLimitMode? = nil,
    seedIdleLimit: Int? = nil
  ) {
    self.seedRatioMode = seedRatioMode
    self.seedRatioLimit = seedRatioLimit
    self.seedIdleMode = seedIdleMode
    self.seedIdleLimit = seedIdleLimit
  }

  /// True when at least one seeding limit property is set.
  public var hasAnyUpdate: Bool {
    seedRatioMode != nil || seedRatioLimit != nil || seedIdleMode != nil || seedIdleLimit != nil
  }
}

private struct TorrentSetSeedingLimitsArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
  let seedRatioMode: Int?
  let seedRatioLimit: Double?
  let seedIdleMode: Int?
  let seedIdleLimit: Int?
}

private struct TorrentSetLabelsArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
  let labels: [String]
}

private struct TorrentSetLocationArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
  let location: String
  let move: Bool
}

/// Partial update payload for per-torrent bandwidth limits and queue priority.
public struct TorrentBandwidthUpdate: Equatable, Sendable {
  /// Updated download speed limit enabled flag.
  public var downloadLimited: Bool?
  /// Updated download speed limit in KB/s.
  public var downloadLimit: Int?
  /// Updated upload speed limit enabled flag.
  public var uploadLimited: Bool?
  /// Updated upload speed limit in KB/s.
  public var uploadLimit: Int?
  /// Updated global session limits honor flag.
  public var honorsSessionLimits: Bool?
  /// Updated torrent bandwidth priority.
  public var bandwidthPriority: TorrentBandwidthPriority?

  /// Creates a per-torrent bandwidth update.
  public init(
    downloadLimited: Bool? = nil,
    downloadLimit: Int? = nil,
    uploadLimited: Bool? = nil,
    uploadLimit: Int? = nil,
    honorsSessionLimits: Bool? = nil,
    bandwidthPriority: TorrentBandwidthPriority? = nil
  ) {
    self.downloadLimited = downloadLimited
    self.downloadLimit = downloadLimit
    self.uploadLimited = uploadLimited
    self.uploadLimit = uploadLimit
    self.honorsSessionLimits = honorsSessionLimits
    self.bandwidthPriority = bandwidthPriority
  }

  /// True when at least one bandwidth property is set.
  public var hasAnyUpdate: Bool {
    downloadLimited != nil || downloadLimit != nil || uploadLimited != nil
      || uploadLimit != nil || honorsSessionLimits != nil || bandwidthPriority != nil
  }
}

private struct TorrentSetBandwidthArguments: Encodable {
  let ids: [TransmissionWireTorrentID]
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
  let ids: [TransmissionWireTorrentID]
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

private struct TorrentFilePathsResponse: Decodable {
  struct Entry: Decodable {
    let id: Int
    let hashString: String?
    let torrentFile: String?

    enum CodingKeys: String, CodingKey {
      case id
      case hashString
      case hashStringSnake = "hash_string"
      case torrentFile
      case torrentFileSnake = "torrent_file"
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      id = try container.decode(Int.self, forKey: .id)
      hashString =
        try container.decodeIfPresent(String.self, forKey: .hashString)
        ?? container.decodeIfPresent(String.self, forKey: .hashStringSnake)
      torrentFile =
        try container.decodeIfPresent(String.self, forKey: .torrentFile)
        ?? container.decodeIfPresent(String.self, forKey: .torrentFileSnake)
    }
  }

  let torrents: [Entry]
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
      let resolvedID =
        TorrentID(validating: added.hashString) ?? .fallback(transmissionID: added.id)
      return AddTorrentResult(
        id: resolvedID,
        transmissionID: added.id,
        name: added.name,
        hashString: added.hashString,
        isDuplicate: false
      )
    }
    if let dup = torrentDuplicate {
      let resolvedID = TorrentID(validating: dup.hashString) ?? .fallback(transmissionID: dup.id)
      return AddTorrentResult(
        id: resolvedID,
        transmissionID: dup.id,
        name: dup.name,
        hashString: dup.hashString,
        isDuplicate: true
      )
    }
    throw TransmissionRPCError.decodingError(
      L10n.string("Expected torrent-added or torrent-duplicate in torrent-add response.")
    )
  }
}
