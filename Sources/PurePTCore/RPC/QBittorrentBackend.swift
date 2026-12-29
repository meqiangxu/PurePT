import Foundation

/// Thread-safe qBittorrent WebUI API v2 client with isolated per-actor session cookie auth.
public actor QBittorrentBackend: TorrentBackend {
  /// Recognized qBittorrent WebUI session cookie (`SID` or `QBT_SID_<port>`).
  public struct SessionCookie: Equatable, Sendable {
    /// Exact cookie name returned by the daemon (for example `SID` or `QBT_SID_8080`).
    public let name: String
    /// Raw session cookie value returned by the daemon.
    public let value: String

    /// Creates a `SessionCookie`.
    public init(name: String, value: String) {
      self.name = name
      self.value = value
    }

    /// Outgoing `Cookie` header pair formatted as `<name>=<value>`.
    public var headerValue: String {
      "\(name)=\(value)"
    }
  }

  /// Daemon engine kind implemented by this backend.
  public nonisolated var engineKind: EngineKind { .qbittorrent }

  /// Maximum number of concurrent `torrents/files` requests issued by `getTorrentFileLists(ids:)`.
  public static let maxConcurrentFileListRequests = 8

  /// Dedicated ephemeral `URLSession` with shared cookie storage disabled.
  public static let defaultSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.httpMaximumConnectionsPerHost = maxConcurrentFileListRequests
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 120
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
  }()

  var profile: ServerProfile
  var profileEpoch: UInt64 = 0
  var auth = SessionAuthState()
  var cache = MainDataCacheStore()
  var cachedWebAPIVersion: QBittorrentWebAPIVersion?
  var cachedAppVersion: String?
  var syncMainDataInFlight = false
  var syncMainDataWaiters: [SyncSlotWaiter] = []
  var altSpeedUpdateInFlight = false
  var altSpeedUpdateWaiters: [SyncSlotWaiter] = []
  let transport: any RPCTransport
  let decoder: JSONDecoder
  let beforeRequestSnapshot: (@Sendable (String) async -> Void)?
  let onAltSpeedUpdateQueued: (@Sendable () -> Void)?
  let onLoginWaiterQueued: (@Sendable () -> Void)?
  let retrySleep: @Sendable (UInt64) async throws -> Void

  static let trackerCacheTTL: TimeInterval = 60
  static let trackerErrorProbeCooldown: TimeInterval = 15
  static let maxTrackerProbesPerSync = 8
  static let torrentInfoHashChunkSize = 100

  /// Creates a qBittorrent backend bound to `profile` and an optional custom `transport`.
  public init(
    profile: ServerProfile,
    transport: any RPCTransport = QBittorrentBackend.defaultSession
  ) {
    self.profile = profile
    self.transport = transport
    self.decoder = JSONDecoder()
    self.beforeRequestSnapshot = nil
    self.onAltSpeedUpdateQueued = nil
    self.onLoginWaiterQueued = nil
    self.retrySleep = { try await Task.sleep(nanoseconds: $0) }
  }

  /// Internal initializer allowing deterministic concurrency hook injection in unit tests.
  init(
    profile: ServerProfile,
    transport: any RPCTransport,
    beforeRequestSnapshot: (@Sendable (String) async -> Void)?,
    onAltSpeedUpdateQueued: (@Sendable () -> Void)? = nil,
    onLoginWaiterQueued: (@Sendable () -> Void)? = nil,
    retrySleep: @escaping @Sendable (UInt64) async throws -> Void
  ) {
    self.profile = profile
    self.transport = transport
    self.decoder = JSONDecoder()
    self.beforeRequestSnapshot = beforeRequestSnapshot
    self.onAltSpeedUpdateQueued = onAltSpeedUpdateQueued
    self.onLoginWaiterQueued = onLoginWaiterQueued
    self.retrySleep = retrySleep
  }

  /// Active server profile used for outgoing API requests.
  public var currentProfile: ServerProfile {
    profile
  }

  /// Monotonically incremented epoch bumped whenever connection or credential fields change.
  public var currentProfileEpoch: UInt64 {
    profileEpoch
  }

  /// Current session cookie token and re-authentication count snapshot.
  public var sessionSyncState: BackendSessionSyncState {
    auth.syncState
  }

  /// Active recognized session cookie (`SID` or `QBT_SID_<port>`) retained for the current profile.
  public var activeSessionCookie: SessionCookie? {
    auth.sessionCookie
  }

  /// Updates the active server profile, invalidating session cookies and sync caches when needed.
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
      clearCachedState()
    }
    profile = newProfile
  }

  /// Clears cached session cookie, version cache, and `sync/maindata` state.
  public func clearSession() {
    clearCachedState()
  }

  private func clearCachedState() {
    cachedWebAPIVersion = nil
    cachedAppVersion = nil
    cache.reset()
    if let handshake = auth.reset() {
      handshake.finish(with: .failure(TransmissionRPCError.profileChanged))
    }
  }
}
