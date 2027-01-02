import Foundation

/// Snapshot of the active backend session identifier and rotation count.
public struct BackendSessionSyncState: Equatable, Sendable {
  /// Current session identifier or cookie token if negotiated.
  public let sessionID: String?
  /// Total number of session rotations or re-authentications observed.
  public let rotationCount: Int

  /// Creates a `BackendSessionSyncState`.
  public init(sessionID: String?, rotationCount: Int) {
    self.sessionID = sessionID
    self.rotationCount = rotationCount
  }
}

/// Snapshot of the active backend profile and its monotonically incremented epoch.
public struct BackendProfileSnapshot: Equatable, Sendable {
  /// Active server profile captured on the backend actor executor.
  public let profile: ServerProfile
  /// Profile generation epoch captured atomically with `profile`.
  public let epoch: UInt64

  /// Creates a `BackendProfileSnapshot`.
  public init(profile: ServerProfile, epoch: UInt64) {
    self.profile = profile
    self.epoch = epoch
  }
}

/// Task-local binding asserting that RPC calls on a shared backend target one profile generation.
public struct BackendProfileBinding: Equatable, Sendable {
  /// Identity of the bound backend actor instance (`UInt(bitPattern: ObjectIdentifier(backend))`).
  public let backendID: UInt
  /// Expected profile UUID for outgoing requests.
  public let expectedProfileID: UUID
  /// Expected monotonically incremented profile epoch for outgoing requests.
  public let expectedEpoch: UInt64

  /// Active task-local binding checked atomically inside backend actors before dispatching RPCs.
  @TaskLocal public static var current: BackendProfileBinding?

  /// Recheck the inspector after any backend discovery or authentication awaits.
  @TaskLocal static var submissionAllowed: (@Sendable () async -> Bool)?

  /// Restrict only the confirmed mutation and its retries to the evaluated daemon session.
  @TaskLocal static var confirmedSession: BackendSessionSyncState?

  static func validateConfirmedSession(for backend: some Actor, state: BackendSessionSyncState)
    throws
  {
    guard current?.backendID == UInt(bitPattern: ObjectIdentifier(backend)),
      let confirmedSession
    else { return }
    guard state == confirmedSession else { throw TransmissionRPCError.profileChanged }
  }

  /// Creates a `BackendProfileBinding`.
  public init(backendID: UInt, expectedProfileID: UUID, expectedEpoch: UInt64) {
    self.backendID = backendID
    self.expectedProfileID = expectedProfileID
    self.expectedEpoch = expectedEpoch
  }

  /// Runs `operation` with `binding` active on the current task hierarchy.
  public static func withBinding<T: Sendable>(
    _ binding: BackendProfileBinding,
    operation: () async throws -> T
  ) async throws -> T {
    try await $current.withValue(binding, operation: operation)
  }

  /// Runs `operation` with a task-local guard revalidated before each outgoing RPC and retry.
  public static func withSubmissionCheck<T: Sendable>(
    _ check: @escaping @Sendable () async -> Bool,
    isolation: isolated (any Actor)? = #isolation,
    operation: () async throws -> T
  ) async rethrows -> T {
    let parentCheck = submissionAllowed
    let combined: @Sendable () async -> Bool = {
      if let parentCheck, !(await parentCheck()) {
        return false
      }
      return await check()
    }
    return try await $submissionAllowed.withValue(
      combined, operation: operation, isolation: isolation
    )
  }

  /// Throws `TransmissionRPCError.profileChanged` if `backend` no longer matches this binding.
  public func validate(
    for backend: some Actor,
    currentProfileID: UUID,
    currentEpoch: UInt64
  ) throws {
    guard backendID == UInt(bitPattern: ObjectIdentifier(backend)) else { return }
    guard currentEpoch == expectedEpoch, currentProfileID == expectedProfileID else {
      throw TransmissionRPCError.profileChanged
    }
  }
}

/// Revalidates a pending add immediately before each transmission, including retries.
public typealias TorrentAddCheck = @Sendable () async -> Bool

/// Outcome of requesting raw torrent metainfo bytes from a backend.
public enum TorrentExportResult: Equatable, Sendable {
  /// Backend returned raw bytes along with an optional HTTP content type header.
  case exported(data: Data, contentType: String?)
  /// Backend does not support direct HTTP torrent file export.
  case unsupported(reason: String)
  /// Backend refused the export request due to authorization failure.
  case denied(reason: String)
  /// Requested torrent metadata was not found on the backend.
  case missing(reason: String)
  /// Export response conflicted with the requested identity or backend state.
  case conflict(reason: String)
  /// Export could not be completed because the source was unavailable or failed.
  case unavailable(reason: String)
}

/// Backend-agnostic BitTorrent daemon client interface.
public protocol TorrentBackend: Actor {
  /// Daemon engine kind implemented by this backend.
  nonisolated var engineKind: EngineKind { get }

  /// Static capability flags for this backend engine.
  nonisolated var capabilities: BackendCapabilities { get }

  /// Active server profile used for outgoing requests.
  var currentProfile: ServerProfile { get }

  /// Monotonically incremented epoch bumped whenever connection or credential fields change.
  var currentProfileEpoch: UInt64 { get }

  /// Current session identifier and rotation count snapshot.
  var sessionSyncState: BackendSessionSyncState { get }

  /// Updates the active server profile, invalidating session state and caches when needed.
  func updateProfile(_ newProfile: ServerProfile)

  /// Clears cached session credentials and backend-local mappings.
  func clearSession()

  /// Fetches daemon session configuration.
  func getSession() async throws -> SessionConfig

  /// Fetches daemon session configuration with a custom request timeout.
  func getSession(timeout: TimeInterval) async throws -> SessionConfig

  /// Applies partial session configuration updates.
  func setSession(_ updates: SessionUpdate) async throws

  /// Enforces PT Safe Mode by disabling DHT, PEX, and LPD/LSD on the daemon.
  func enforcePTSafeMode() async throws

  /// Enforces PT Safe Mode with a custom request timeout.
  func enforcePTSafeMode(timeout: TimeInterval) async throws

  /// Fetches global daemon transfer statistics.
  func getSessionStats() async throws -> SessionStats

  /// Fetches global daemon transfer statistics with a custom request timeout.
  func getSessionStats(timeout: TimeInterval) async throws -> SessionStats

  /// Fetches global daemon transfer speeds with a custom request timeout without requiring a
  /// torrent listing.
  func getTransferSpeeds(timeout: TimeInterval) async throws -> SessionTransferSpeeds

  /// Fetches lightweight torrent summaries for background fleet monitoring.
  func getFleetTorrentSummaries(timeout: TimeInterval) async throws -> [FleetTorrentSummary]

  /// Fetches global transfer statistics and lightweight torrent summaries for a fleet poll.
  func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry

  /// Tests whether the configured BitTorrent peer port is externally reachable.
  func portTest() async throws -> Bool

  /// Queries available free disk space at `path` on the daemon host.
  func getFreeSpace(path: String) async throws -> FreeSpaceResult

  /// Fetches all torrents or a specific subset identified by canonical `TorrentID` values.
  func getTorrents(
    ids: [TorrentID]?,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> [Torrent]

  /// Queries recently active or delta-updated torrents.
  func getRecentlyActiveTorrents() async throws -> TorrentDeltaResponse

  /// Fetches torrents or deltas for `target`.
  func getTorrentDelta(
    target: TorrentQueryTarget,
    includeFiles: Bool,
    includeFileStats: Bool?,
    includePeers: Bool,
    includePieces: Bool
  ) async throws -> TorrentDeltaResponse

  /// Fetches lightweight file lists for collision checks.
  func getTorrentFileLists(ids: [TorrentID]) async throws -> [TorrentID: [TorrentFile]]

  /// Adds a torrent from base64-encoded `.torrent` metainfo.
  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult

  /// Adds a torrent from a magnet URI or remote file path.
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult

  /// Starts the specified torrents (or all torrents when `ids` is `nil`).
  func startTorrents(ids: [TorrentID]?) async throws

  /// Stops the specified torrents (or all torrents when `ids` is `nil`).
  func stopTorrents(ids: [TorrentID]?) async throws

  /// Verifies local data for the specified torrents.
  func verifyTorrents(ids: [TorrentID]) async throws

  /// Re-announces the specified torrents to their trackers.
  func reannounceTorrents(ids: [TorrentID]) async throws

  /// Removes the specified torrents, optionally deleting local data.
  func removeTorrents(ids: [TorrentID], deleteLocalData: Bool) async throws

  /// Updates wanted/unwanted selection for file indices inside `torrentID`.
  func setFilesWanted(torrentID: TorrentID, fileIndices: [Int], wanted: Bool) async throws

  /// Updates download priority for file indices inside `torrentID`.
  func setFilesPriority(
    torrentID: TorrentID,
    fileIndices: [Int],
    priority: TorrentFilePriority
  ) async throws

  /// Updates per-torrent ratio and idle seeding limits for `ids`.
  func setTorrentSeedingLimits(
    ids: [TorrentID],
    update: TorrentSeedingLimitsUpdate
  ) async throws

  /// Replaces the label/tag list for the specified torrents.
  func setTorrentLabels(ids: [TorrentID], labels: [String]) async throws

  /// Fetches server-configured categories (supported when `capabilities.supportsCategories`).
  func getCategories() async throws -> [TorrentCategory]

  /// Creates a category with an optional save path.
  func createCategory(name: String, savePath: String) async throws

  /// Edits the save path of an existing category.
  func editCategory(name: String, savePath: String) async throws

  /// Removes the specified categories (torrents inside become uncategorized).
  func removeCategories(names: [String]) async throws

  /// Assigns or clears (`nil` / empty) the category on `ids` without altering tags.
  func setTorrentCategory(ids: [TorrentID], category: String?) async throws

  /// Explicitly enables or disables automatic torrent management on the specified torrents.
  func setTorrentAutoManagement(ids: [TorrentID], enabled: Bool) async throws

  /// Adds a torrent from base64-encoded `.torrent` metainfo with optional category & autoTMM.
  func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult

  /// Adds a torrent from a magnet URI or remote file path with optional category & auto-management.
  func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult

  /// Relocates or re-points the download directory for the specified torrents.
  func setLocation(ids: [TorrentID], location: String, move: Bool) async throws

  /// Applies per-torrent bandwidth limits and priority settings to `ids`.
  func setTorrentBandwidth(ids: [TorrentID], update: TorrentBandwidthUpdate) async throws

  /// Reorders the specified torrents in the daemon queue.
  func moveTorrentQueue(ids: [TorrentID], action: TorrentQueueAction) async throws

  /// Applies tracker list or add/remove/replace mutations for `ids`.
  func setTorrentTrackers(ids: [TorrentID], update: TorrentTrackerUpdate) async throws

  /// Updates trackers on `ids`, falling back from `trackerList` to legacy actions if unsupported.
  func updateTorrentTrackers(
    ids: [TorrentID],
    trackerList: String?,
    fallbackUpdate: TorrentTrackerUpdate,
    preferTrackerList: Bool
  ) async throws

  /// Requests raw torrent metainfo bytes for a single task without mutating the daemon.
  func exportTorrentFile(
    id: TorrentID,
    timeout: TimeInterval,
    expectedEpoch: UInt64?
  ) async throws -> TorrentExportResult
}

extension TorrentBackend {
  /// Static capability flags derived from `engineKind` by default.
  public nonisolated var capabilities: BackendCapabilities {
    engineKind.capabilities
  }

  /// Returns an unsupported export result for backends without HTTP torrent export.
  public func exportTorrentFile(
    id: TorrentID,
    timeout: TimeInterval = 15,
    expectedEpoch: UInt64? = nil
  ) async throws -> TorrentExportResult {
    .unsupported(reason: L10n.string("This backend does not support direct torrent export."))
  }

  /// Enforces PT Safe Mode with a custom request timeout (defaults to `enforcePTSafeMode()`).
  public func enforcePTSafeMode(timeout: TimeInterval) async throws {
    try await enforcePTSafeMode()
  }

  /// Fetches global daemon transfer speeds with the default 10-second timeout.
  public func getTransferSpeeds() async throws -> SessionTransferSpeeds {
    try await getTransferSpeeds(timeout: 10)
  }

  /// Fetches global daemon transfer speeds via `getSessionStats(timeout:)`.
  public func getTransferSpeeds(timeout: TimeInterval) async throws -> SessionTransferSpeeds {
    let stats = try await getSessionStats(timeout: timeout)
    return SessionTransferSpeeds(
      downloadSpeed: stats.downloadSpeed,
      uploadSpeed: stats.uploadSpeed
    )
  }

  /// Fetches lightweight torrent summaries with a default 8-second timeout.
  public func getFleetTorrentSummaries(
    timeout: TimeInterval = 8
  ) async throws -> [FleetTorrentSummary] {
    try await getFleetTorrentSummaries(timeout: timeout)
  }

  /// Fetches stats and torrent summaries concurrently for a fleet poll.
  public func getFleetTelemetry(timeout: TimeInterval) async throws -> FleetPollTelemetry {
    async let stats = getSessionStats(timeout: timeout)
    async let summaries = getFleetTorrentSummaries(timeout: timeout)
    return try await FleetPollTelemetry(stats: stats, summaries: summaries)
  }

  /// Fetches all torrents or a specific subset with optional inspector detail flags.
  public func getTorrents(
    ids: [TorrentID]? = nil,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> [Torrent] {
    try await getTorrents(
      ids: ids,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
      includePeers: includePeers,
      includePieces: includePieces
    )
  }

  /// Fetches torrents or deltas with optional inspector detail flags.
  public func getTorrentDelta(
    target: TorrentQueryTarget = .all,
    includeFiles: Bool = false,
    includeFileStats: Bool? = nil,
    includePeers: Bool = false,
    includePieces: Bool = false
  ) async throws -> TorrentDeltaResponse {
    try await getTorrentDelta(
      target: target,
      includeFiles: includeFiles,
      includeFileStats: includeFileStats,
      includePeers: includePeers,
      includePieces: includePieces
    )
  }

  /// Adds a torrent from base64-encoded `.torrent` metainfo with default options.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = [],
    filesUnwanted: [Int] = []
  ) async throws -> AddTorrentResult {
    try await addTorrent(
      metainfoBase64: metainfoBase64,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      filesUnwanted: filesUnwanted,
      canSubmit: nil
    )
  }

  /// Adds a torrent from a magnet URI or remote file path with default options.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = []
  ) async throws -> AddTorrentResult {
    try await addTorrent(
      filenameOrMagnet: filenameOrMagnet,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      canSubmit: nil
    )
  }

  /// Default unsupported implementation for backends without category support.
  public func getCategories() async throws -> [TorrentCategory] {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Categories are not supported by this backend.")
    )
  }

  /// Default unsupported implementation for backends without category support.
  public func createCategory(name: String, savePath: String) async throws {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Categories are not supported by this backend.")
    )
  }

  /// Default unsupported implementation for backends without category support.
  public func editCategory(name: String, savePath: String) async throws {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Categories are not supported by this backend.")
    )
  }

  /// Default unsupported implementation for backends without category support.
  public func removeCategories(names: [String]) async throws {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Categories are not supported by this backend.")
    )
  }

  /// Default unsupported implementation for backends without category support.
  public func setTorrentCategory(ids: [TorrentID], category: String?) async throws {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Categories are not supported by this backend.")
    )
  }

  /// Default unsupported implementation for backends without automatic torrent management.
  public func setTorrentAutoManagement(ids: [TorrentID], enabled: Bool) async throws {
    throw TransmissionRPCError.invalidArgument(
      L10n.string("Automatic torrent management is not supported by this backend.")
    )
  }

  /// Default forwarding implementation for backends without category support.
  public func addTorrent(
    metainfoBase64: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    filesUnwanted: [Int],
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    if TorrentCategoryUtility.normalizeName(category) != nil || autoManaged != nil {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Categories are not supported by this backend.")
      )
    }
    return try await addTorrent(
      metainfoBase64: metainfoBase64,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      filesUnwanted: filesUnwanted,
      canSubmit: canSubmit
    )
  }

  /// Default forwarding implementation for backends without category support.
  public func addTorrent(
    filenameOrMagnet: String,
    downloadDir: String?,
    paused: Bool,
    labels: [String],
    category: String?,
    autoManaged: Bool?,
    canSubmit: TorrentAddCheck?
  ) async throws -> AddTorrentResult {
    if TorrentCategoryUtility.normalizeName(category) != nil || autoManaged != nil {
      throw TransmissionRPCError.invalidArgument(
        L10n.string("Categories are not supported by this backend.")
      )
    }
    return try await addTorrent(
      filenameOrMagnet: filenameOrMagnet,
      downloadDir: downloadDir,
      paused: paused,
      labels: labels,
      canSubmit: canSubmit
    )
  }

  /// Atomically returns the backend's active profile and monotonically incremented epoch.
  public var profileSnapshot: BackendProfileSnapshot {
    BackendProfileSnapshot(profile: currentProfile, epoch: currentProfileEpoch)
  }
}

/// Factory for creating the concrete `TorrentBackend` matching a `ServerProfile`.
public enum TorrentBackendFactory {
  /// Returns a `TorrentBackend` configured for `profile.engine`.
  public static func makeBackend(
    profile: ServerProfile,
    transport: (any RPCTransport)? = nil
  ) -> any TorrentBackend {
    switch profile.engine {
    case .transmission:
      return TransmissionRPCClient(
        profile: profile,
        transport: transport ?? TransmissionRPCClient.defaultSession
      )
    case .qbittorrent:
      return QBittorrentBackend(
        profile: profile,
        transport: transport ?? QBittorrentBackend.defaultSession
      )
    }
  }
}
