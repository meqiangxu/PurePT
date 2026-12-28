import Foundation

/// Reachability status reported by the Transmission peer port test.
public enum PortReachability: Equatable, Sendable {
  /// Port reachability has not yet been tested.
  case unknown
  /// Port test RPC is currently in flight.
  case testing
  /// Peer port is reachable from external peers.
  case open
  /// Peer port is closed or unreachable.
  case closed
  /// Port test failed with a redacted diagnostic message.
  case failed(String)

  /// True while a port test request is currently in progress.
  public var isTesting: Bool {
    if case .testing = self { return true }
    return false
  }
}

/// Cumulative or session transfer usage statistics reported by Transmission.
public struct UsageStats: Codable, Hashable, Sendable {
  /// Total bytes uploaded.
  public let uploadedBytes: Int64
  /// Total bytes downloaded.
  public let downloadedBytes: Int64
  /// Number of torrent files added.
  public let filesAdded: Int
  /// Number of daemon sessions started.
  public let sessionCount: Int
  /// Active seconds recorded by the daemon.
  public let secondsActive: Int64

  enum CodingKeys: String, CodingKey {
    case uploadedBytes, downloadedBytes, filesAdded, sessionCount, secondsActive
  }

  /// Creates a usage statistics summary.
  public init(
    uploadedBytes: Int64 = 0,
    downloadedBytes: Int64 = 0,
    filesAdded: Int = 0,
    sessionCount: Int = 0,
    secondsActive: Int64 = 0
  ) {
    self.uploadedBytes = uploadedBytes
    self.downloadedBytes = downloadedBytes
    self.filesAdded = filesAdded
    self.sessionCount = sessionCount
    self.secondsActive = secondsActive
  }

  /// Decodes usage statistics with zero defaults for missing keys.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    uploadedBytes = try c.decodeIfPresent(Int64.self, forKey: .uploadedBytes) ?? 0
    downloadedBytes = try c.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
    filesAdded = try c.decodeIfPresent(Int.self, forKey: .filesAdded) ?? 0
    sessionCount = try c.decodeIfPresent(Int.self, forKey: .sessionCount) ?? 0
    secondsActive = try c.decodeIfPresent(Int64.self, forKey: .secondsActive) ?? 0
  }

  /// Computed upload/download ratio (`-2` when uploaded > 0 with 0 downloaded).
  public var ratio: Double {
    guard downloadedBytes > 0 else { return uploadedBytes > 0 ? -2 : 0 }
    return Double(uploadedBytes) / Double(downloadedBytes)
  }
}

/// Global transfer speeds, torrent counts, and session totals from `session-stats`.
public struct SessionStats: Codable, Hashable, Sendable {
  /// Count of currently active torrents.
  public let activeTorrentCount: Int
  /// Aggregate download speed in bytes/sec.
  public let downloadSpeed: Int64
  /// Count of paused torrents.
  public let pausedTorrentCount: Int
  /// Total torrent count on the daemon.
  public let torrentCount: Int
  /// Aggregate upload speed in bytes/sec.
  public let uploadSpeed: Int64
  /// All-time cumulative usage stats.
  public let cumulativeStats: UsageStats
  /// Current daemon run usage stats.
  public let currentStats: UsageStats

  enum CodingKeys: String, CodingKey {
    case activeTorrentCount
    case downloadSpeed
    case pausedTorrentCount
    case torrentCount
    case uploadSpeed
    case cumulativeStats = "cumulative-stats"
    case currentStats = "current-stats"
  }

  /// Creates a `SessionStats` snapshot.
  public init(
    activeTorrentCount: Int = 0,
    downloadSpeed: Int64 = 0,
    pausedTorrentCount: Int = 0,
    torrentCount: Int = 0,
    uploadSpeed: Int64 = 0,
    cumulativeStats: UsageStats = UsageStats(),
    currentStats: UsageStats = UsageStats()
  ) {
    self.activeTorrentCount = activeTorrentCount
    self.downloadSpeed = downloadSpeed
    self.pausedTorrentCount = pausedTorrentCount
    self.torrentCount = torrentCount
    self.uploadSpeed = uploadSpeed
    self.cumulativeStats = cumulativeStats
    self.currentStats = currentStats
  }

  /// Decodes session statistics with resilient defaults.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    activeTorrentCount = try c.decodeIfPresent(Int.self, forKey: .activeTorrentCount) ?? 0
    downloadSpeed = try c.decodeIfPresent(Int64.self, forKey: .downloadSpeed) ?? 0
    pausedTorrentCount = try c.decodeIfPresent(Int.self, forKey: .pausedTorrentCount) ?? 0
    torrentCount = try c.decodeIfPresent(Int.self, forKey: .torrentCount) ?? 0
    uploadSpeed = try c.decodeIfPresent(Int64.self, forKey: .uploadSpeed) ?? 0
    cumulativeStats =
      try c.decodeIfPresent(UsageStats.self, forKey: .cumulativeStats) ?? UsageStats()
    currentStats = try c.decodeIfPresent(UsageStats.self, forKey: .currentStats) ?? UsageStats()
  }
}

/// Global daemon transfer speeds without torrent counts or cumulative totals.
public struct SessionTransferSpeeds: Equatable, Sendable {
  /// Aggregate download speed in bytes/sec.
  public let downloadSpeed: Int64
  /// Aggregate upload speed in bytes/sec.
  public let uploadSpeed: Int64

  /// Creates a `SessionTransferSpeeds` snapshot with non-negative speeds.
  public init(downloadSpeed: Int64 = 0, uploadSpeed: Int64 = 0) {
    self.downloadSpeed = max(0, downloadSpeed)
    self.uploadSpeed = max(0, uploadSpeed)
  }
}

/// Bitmask option set representing days of the week for scheduled Turtle Mode.
public struct AltSpeedScheduleDays: OptionSet, Codable, Hashable, Sendable {
  /// Raw 7-bit Transmission weekday bitmask.
  public let rawValue: Int

  /// Creates an `AltSpeedScheduleDays` option set from a raw bitmask.
  public init(rawValue: Int) {
    self.rawValue = rawValue
  }

  /// Sunday bit (`1 << 0`).
  public static let sunday = AltSpeedScheduleDays(rawValue: 1 << 0)
  /// Monday bit (`1 << 1`).
  public static let monday = AltSpeedScheduleDays(rawValue: 1 << 1)
  /// Tuesday bit (`1 << 2`).
  public static let tuesday = AltSpeedScheduleDays(rawValue: 1 << 2)
  /// Wednesday bit (`1 << 3`).
  public static let wednesday = AltSpeedScheduleDays(rawValue: 1 << 3)
  /// Thursday bit (`1 << 4`).
  public static let thursday = AltSpeedScheduleDays(rawValue: 1 << 4)
  /// Friday bit (`1 << 5`).
  public static let friday = AltSpeedScheduleDays(rawValue: 1 << 5)
  /// Saturday bit (`1 << 6`).
  public static let saturday = AltSpeedScheduleDays(rawValue: 1 << 6)

  /// Monday through Friday.
  public static let weekdays: AltSpeedScheduleDays = [
    .monday, .tuesday, .wednesday, .thursday, .friday,
  ]
  /// Saturday and Sunday.
  public static let weekends: AltSpeedScheduleDays = [.sunday, .saturday]
  /// All seven days of the week.
  public static let everyDay: AltSpeedScheduleDays = [
    .sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday,
  ]

  /// Bitmask covering all 7 days (`127`).
  public static let allMask = 127

  /// Ordered list of weekdays paired with localized short-name keys.
  public static let orderedDays: [(day: AltSpeedScheduleDays, shortName: String)] = [
    (.sunday, "Sun"),
    (.monday, "Mon"),
    (.tuesday, "Tue"),
    (.wednesday, "Wed"),
    (.thursday, "Thu"),
    (.friday, "Fri"),
    (.saturday, "Sat"),
  ]

  /// Value masked to valid weekday bits.
  public var masked: AltSpeedScheduleDays {
    AltSpeedScheduleDays(rawValue: rawValue & Self.allMask)
  }

  /// Localized human-readable schedule summary.
  public var summaryLabel: String {
    let normalized = masked
    if normalized == .everyDay { return L10n.string("Every day") }
    if normalized == .weekdays { return L10n.string("Weekdays") }
    if normalized == .weekends { return L10n.string("Weekends") }
    let names = Self.orderedDays.compactMap { entry in
      normalized.contains(entry.day) ? L10n.string(entry.shortName) : nil
    }
    return names.isEmpty ? L10n.string("No days") : names.joined(separator: ", ")
  }
}

/// Peer transport encryption requirement configured on the daemon.
public enum PeerEncryptionMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
  /// Require encrypted peer connections.
  case required
  /// Prefer encrypted connections, falling back if needed.
  case preferred
  /// Accept unencrypted connections first.
  case tolerated

  /// Raw Transmission string value.
  public var id: String { rawValue }

  /// Localized short display title.
  public var label: String {
    switch self {
    case .required:
      return L10n.string("Required")
    case .preferred:
      return L10n.string("Preferred")
    case .tolerated:
      return L10n.string("Tolerated")
    }
  }

  /// Localized explanatory subtitle for Settings UI.
  public var subtitle: String {
    switch self {
    case .required:
      return L10n.string(
        "Require encrypted peer connections (helps mitigate ISP throttling, may reduce peer pool)."
      )
    case .preferred:
      return L10n.string(
        "Prefer encrypted connections, falling back to unencrypted peers when needed."
      )
    case .tolerated:
      return L10n.string(
        "Accept unencrypted connections first and use encryption only if requested."
      )
    }
  }

  /// Parses a Transmission RPC encryption string, defaulting unknown values to `.preferred`.
  public init(rpcValue: String?) {
    let normalized =
      rpcValue?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    self = PeerEncryptionMode(rawValue: normalized) ?? .preferred
  }
}

/// qBittorrent peer transport protocol mode (`bittorrent_protocol`).
public enum BittorrentTransportProtocol: Int, CaseIterable, Identifiable, Codable, Hashable,
  Sendable
{
  /// Allow both TCP and µTP peer connections (`0`).
  case tcpAndUTP = 0
  /// Restrict peer connections to TCP only (`1`).
  case tcpOnly = 1
  /// Restrict peer connections to µTP only (`2`).
  case utpOnly = 2

  /// Raw qBittorrent protocol integer.
  public var id: Int { rawValue }

  /// Localized short display title.
  public var label: String {
    switch self {
    case .tcpAndUTP:
      return L10n.string("TCP and µTP")
    case .tcpOnly:
      return L10n.string("TCP only")
    case .utpOnly:
      return L10n.string("µTP only")
    }
  }
}

/// Tracks which peer discovery flags were explicitly reported in a daemon session payload.
public struct PeerDiscoveryFlagAvailability: Equatable, Hashable, Sendable {
  /// Whether the daemon explicitly reported its DHT setting.
  public let dhtReported: Bool
  /// Whether the daemon explicitly reported its PEX setting.
  public let pexReported: Bool
  /// Whether the daemon explicitly reported its LPD/LSD setting.
  public let lpdReported: Bool

  /// All three peer discovery flags were explicitly reported.
  public static let allReported = PeerDiscoveryFlagAvailability()
  /// None of the peer discovery flags were explicitly reported.
  public static let noneReported = PeerDiscoveryFlagAvailability(
    dhtReported: false,
    pexReported: false,
    lpdReported: false
  )

  /// True when DHT, PEX, and LPD/LSD were all explicitly reported by the daemon.
  public var allReported: Bool {
    dhtReported && pexReported && lpdReported
  }

  /// Creates a peer discovery flag availability descriptor.
  public init(
    dhtReported: Bool = true,
    pexReported: Bool = true,
    lpdReported: Bool = true
  ) {
    self.dhtReported = dhtReported
    self.pexReported = pexReported
    self.lpdReported = lpdReported
  }
}

/// Transmission daemon session settings decoded from `session-get`.
public struct SessionConfig: Codable, Hashable, Sendable {
  /// Transmission daemon version string.
  public let version: String
  /// Transmission RPC protocol version.
  public let rpcVersion: Int
  /// Default download directory on the daemon host.
  public let downloadDir: String
  /// Whether Distributed Hash Table (DHT) peer discovery is enabled.
  public let dhtEnabled: Bool
  /// Whether Peer Exchange (PEX) is enabled.
  public let pexEnabled: Bool
  /// Whether Local Peer Discovery (LPD) is enabled.
  public let lpdEnabled: Bool
  /// Tracks which peer discovery flags were explicitly present in the daemon payload.
  public let discoveryFlagsAvailability: PeerDiscoveryFlagAvailability
  /// Configured incoming BitTorrent peer port.
  public let peerPort: Int
  /// Whether global download speed cap is enabled.
  public let speedLimitDownEnabled: Bool
  /// Global download speed cap in KB/s.
  public let speedLimitDown: Int
  /// Whether global upload speed cap is enabled.
  public let speedLimitUpEnabled: Bool
  /// Global upload speed cap in KB/s.
  public let speedLimitUp: Int
  /// Whether Turtle Mode (alt-speed) is currently active.
  public let altSpeedEnabled: Bool
  /// Turtle Mode download cap in KB/s.
  public let altSpeedDown: Int
  /// Turtle Mode upload cap in KB/s.
  public let altSpeedUp: Int
  /// Whether scheduled Turtle Mode is enabled.
  public let altSpeedTimeEnabled: Bool
  /// Scheduled Turtle Mode start time in minutes since midnight.
  public let altSpeedTimeBegin: Int
  /// Scheduled Turtle Mode end time in minutes since midnight.
  public let altSpeedTimeEnd: Int
  /// Scheduled Turtle Mode weekday bitmask.
  public let altSpeedTimeDay: Int
  /// Global share ratio stop threshold.
  public let seedRatioLimit: Double
  /// Whether global share ratio stop limit is enabled.
  public let seedRatioLimited: Bool
  /// Global idle seeding stop timeout in minutes.
  public let idleSeedingLimit: Int
  /// Whether global idle seeding stop limit is enabled.
  public let idleSeedingLimitEnabled: Bool
  /// Whether the daemon randomizes `peerPort` on startup.
  public let peerPortRandomOnStart: Bool
  /// Whether UPnP / NAT-PMP port forwarding is enabled.
  public let portForwardingEnabled: Bool
  /// Whether uTP transport is enabled.
  public let utpEnabled: Bool
  /// qBittorrent peer transport protocol mode when reported by the backend.
  public let bittorrentProtocol: BittorrentTransportProtocol?
  /// Configured peer encryption mode.
  public let encryption: PeerEncryptionMode
  /// Maximum global peer connections.
  public let peerLimitGlobal: Int
  /// Maximum peer connections per torrent.
  public let peerLimitPerTorrent: Int
  /// Whether active download queueing is enabled.
  public let downloadQueueEnabled: Bool
  /// Maximum concurrent downloading torrents.
  public let downloadQueueSize: Int
  /// Whether active seeding queueing is enabled.
  public let seedQueueEnabled: Bool
  /// Maximum concurrent seeding torrents.
  public let seedQueueSize: Int
  /// Whether an incomplete downloads directory is configured.
  public let incompleteDirEnabled: Bool
  /// Path to the incomplete downloads directory.
  public let incompleteDir: String
  /// Whether partial files receive a `.part` suffix.
  public let renamePartialFiles: Bool
  /// Disk cache size in megabytes.
  public let cacheSizeMB: Int
  /// Whether qBittorrent uses automatic disk cache sizing (`disk_cache = -1`).
  public let diskCacheAutomatic: Bool

  enum CodingKeys: String, CodingKey {
    case version
    case rpcVersion = "rpc-version"
    case downloadDir = "download-dir"
    case dhtEnabled = "dht-enabled"
    case pexEnabled = "pex-enabled"
    case lpdEnabled = "lpd-enabled"
    case peerPort = "peer-port"
    case speedLimitDownEnabled = "speed-limit-down-enabled"
    case speedLimitDown = "speed-limit-down"
    case speedLimitUpEnabled = "speed-limit-up-enabled"
    case speedLimitUp = "speed-limit-up"
    case altSpeedEnabled = "alt-speed-enabled"
    case altSpeedDown = "alt-speed-down"
    case altSpeedUp = "alt-speed-up"
    case altSpeedTimeEnabled = "alt-speed-time-enabled"
    case altSpeedTimeBegin = "alt-speed-time-begin"
    case altSpeedTimeEnd = "alt-speed-time-end"
    case altSpeedTimeDay = "alt-speed-time-day"
    case seedRatioLimit
    case seedRatioLimited
    case idleSeedingLimit = "idle-seeding-limit"
    case idleSeedingLimitEnabled = "idle-seeding-limit-enabled"
    case peerPortRandomOnStart = "peer-port-random-on-start"
    case portForwardingEnabled = "port-forwarding-enabled"
    case utpEnabled = "utp-enabled"
    case encryption
    case peerLimitGlobal = "peer-limit-global"
    case peerLimitPerTorrent = "peer-limit-per-torrent"
    case downloadQueueEnabled = "download-queue-enabled"
    case downloadQueueSize = "download-queue-size"
    case seedQueueEnabled = "seed-queue-enabled"
    case seedQueueSize = "seed-queue-size"
    case incompleteDirEnabled = "incomplete-dir-enabled"
    case incompleteDir = "incomplete-dir"
    case renamePartialFiles = "rename-partial-files"
    case cacheSizeMB = "cache-size-mb"
  }

  private enum SnakeFallbackKeys: String, CodingKey {
    case rpcVersion = "rpc_version"
    case downloadDir = "download_dir"
    case dhtEnabled = "dht_enabled"
    case pexEnabled = "pex_enabled"
    case lpdEnabled = "lpd_enabled"
    case peerPort = "peer_port"
    case speedLimitDownEnabled = "speed_limit_down_enabled"
    case speedLimitDown = "speed_limit_down"
    case speedLimitUpEnabled = "speed_limit_up_enabled"
    case speedLimitUp = "speed_limit_up"
    case altSpeedEnabled = "alt_speed_enabled"
    case altSpeedDown = "alt_speed_down"
    case altSpeedUp = "alt_speed_up"
    case altSpeedTimeEnabled = "alt_speed_time_enabled"
    case altSpeedTimeBegin = "alt_speed_time_begin"
    case altSpeedTimeEnd = "alt_speed_time_end"
    case altSpeedTimeDay = "alt_speed_time_day"
    case seedRatioLimit = "seed_ratio_limit"
    case seedRatioLimited = "seed_ratio_limited"
    case idleSeedingLimit = "idle_seeding_limit"
    case idleSeedingLimitEnabled = "idle_seeding_limit_enabled"
    case peerPortRandomOnStart = "peer_port_random_on_start"
    case portForwardingEnabled = "port_forwarding_enabled"
    case utpEnabled = "utp_enabled"
    case peerLimitGlobal = "peer_limit_global"
    case peerLimitPerTorrent = "peer_limit_per_torrent"
    case downloadQueueEnabled = "download_queue_enabled"
    case downloadQueueSize = "download_queue_size"
    case seedQueueEnabled = "seed_queue_enabled"
    case seedQueueSize = "seed_queue_size"
    case incompleteDirEnabled = "incomplete_dir_enabled"
    case incompleteDir = "incomplete_dir"
    case renamePartialFiles = "rename_partial_files"
    case cacheSizeMB = "cache_size_mb"
  }

  /// Creates a `SessionConfig` snapshot (defaults to PT-safe discovery disabled).
  public init(
    version: String = "",
    rpcVersion: Int = 0,
    downloadDir: String = "",
    dhtEnabled: Bool = false,
    pexEnabled: Bool = false,
    lpdEnabled: Bool = false,
    peerPort: Int = 51413,
    speedLimitDownEnabled: Bool = false,
    speedLimitDown: Int = 0,
    speedLimitUpEnabled: Bool = false,
    speedLimitUp: Int = 0,
    altSpeedEnabled: Bool = false,
    altSpeedDown: Int = 50,
    altSpeedUp: Int = 50,
    altSpeedTimeEnabled: Bool = false,
    altSpeedTimeBegin: Int = 540,
    altSpeedTimeEnd: Int = 1020,
    altSpeedTimeDay: Int = AltSpeedScheduleDays.everyDay.rawValue,
    seedRatioLimit: Double = 2.0,
    seedRatioLimited: Bool = false,
    idleSeedingLimit: Int = 30,
    idleSeedingLimitEnabled: Bool = false,
    peerPortRandomOnStart: Bool = false,
    portForwardingEnabled: Bool = false,
    utpEnabled: Bool = true,
    bittorrentProtocol: BittorrentTransportProtocol? = nil,
    encryption: PeerEncryptionMode = .preferred,
    peerLimitGlobal: Int = 200,
    peerLimitPerTorrent: Int = 50,
    downloadQueueEnabled: Bool = true,
    downloadQueueSize: Int = 5,
    seedQueueEnabled: Bool = false,
    seedQueueSize: Int = 10,
    incompleteDirEnabled: Bool = false,
    incompleteDir: String = "",
    renamePartialFiles: Bool = true,
    cacheSizeMB: Int = 4,
    diskCacheAutomatic: Bool = false,
    discoveryFlagsAvailability: PeerDiscoveryFlagAvailability = .allReported
  ) {
    self.version = version
    self.rpcVersion = rpcVersion
    self.downloadDir = downloadDir
    self.dhtEnabled = dhtEnabled
    self.pexEnabled = pexEnabled
    self.lpdEnabled = lpdEnabled
    self.discoveryFlagsAvailability = discoveryFlagsAvailability
    self.peerPort = peerPort
    self.speedLimitDownEnabled = speedLimitDownEnabled
    self.speedLimitDown = max(0, speedLimitDown)
    self.speedLimitUpEnabled = speedLimitUpEnabled
    self.speedLimitUp = max(0, speedLimitUp)
    self.altSpeedEnabled = altSpeedEnabled
    self.altSpeedDown = max(0, altSpeedDown)
    self.altSpeedUp = max(0, altSpeedUp)
    self.altSpeedTimeEnabled = altSpeedTimeEnabled
    self.altSpeedTimeBegin = min(max(0, altSpeedTimeBegin), 1439)
    self.altSpeedTimeEnd = min(max(0, altSpeedTimeEnd), 1439)
    self.altSpeedTimeDay = altSpeedTimeDay & AltSpeedScheduleDays.allMask
    self.seedRatioLimit = seedRatioLimit
    self.seedRatioLimited = seedRatioLimited
    self.idleSeedingLimit = idleSeedingLimit
    self.idleSeedingLimitEnabled = idleSeedingLimitEnabled
    self.peerPortRandomOnStart = peerPortRandomOnStart
    self.portForwardingEnabled = portForwardingEnabled
    self.utpEnabled = utpEnabled
    self.bittorrentProtocol = bittorrentProtocol
    self.encryption = encryption
    self.peerLimitGlobal = max(0, peerLimitGlobal)
    self.peerLimitPerTorrent = max(0, peerLimitPerTorrent)
    self.downloadQueueEnabled = downloadQueueEnabled
    self.downloadQueueSize = max(0, downloadQueueSize)
    self.seedQueueEnabled = seedQueueEnabled
    self.seedQueueSize = max(0, seedQueueSize)
    self.incompleteDirEnabled = incompleteDirEnabled
    self.incompleteDir = incompleteDir
    self.renamePartialFiles = renamePartialFiles
    self.cacheSizeMB = max(0, cacheSizeMB)
    self.diskCacheAutomatic = diskCacheAutomatic
  }

  /// Decodes `SessionConfig` from kebab-case or snake_case JSON, failing closed for PT discovery.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let snake = try decoder.container(keyedBy: SnakeFallbackKeys.self)
    version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    rpcVersion =
      try c.decodeIfPresent(Int.self, forKey: .rpcVersion)
      ?? snake.decodeIfPresent(Int.self, forKey: .rpcVersion)
      ?? 0
    downloadDir =
      try c.decodeIfPresent(String.self, forKey: .downloadDir)
      ?? snake.decodeIfPresent(String.self, forKey: .downloadDir)
      ?? ""
    // Fail closed if peer-discovery flags are missing so unknown daemon state is never PT-safe.
    let rawDHT =
      try c.decodeIfPresent(Bool.self, forKey: .dhtEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .dhtEnabled)
    let rawPEX =
      try c.decodeIfPresent(Bool.self, forKey: .pexEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .pexEnabled)
    let rawLPD =
      try c.decodeIfPresent(Bool.self, forKey: .lpdEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .lpdEnabled)
    dhtEnabled = rawDHT ?? true
    pexEnabled = rawPEX ?? true
    lpdEnabled = rawLPD ?? true
    discoveryFlagsAvailability = PeerDiscoveryFlagAvailability(
      dhtReported: rawDHT != nil,
      pexReported: rawPEX != nil,
      lpdReported: rawLPD != nil
    )
    peerPort =
      try c.decodeIfPresent(Int.self, forKey: .peerPort)
      ?? snake.decodeIfPresent(Int.self, forKey: .peerPort)
      ?? 51413
    speedLimitDownEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .speedLimitDownEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .speedLimitDownEnabled)
      ?? false
    speedLimitDown = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .speedLimitDown)
        ?? snake.decodeIfPresent(Int.self, forKey: .speedLimitDown)
        ?? 0
    )
    speedLimitUpEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .speedLimitUpEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .speedLimitUpEnabled)
      ?? false
    speedLimitUp = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .speedLimitUp)
        ?? snake.decodeIfPresent(Int.self, forKey: .speedLimitUp)
        ?? 0
    )
    altSpeedEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .altSpeedEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .altSpeedEnabled)
      ?? false
    altSpeedDown = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .altSpeedDown)
        ?? snake.decodeIfPresent(Int.self, forKey: .altSpeedDown)
        ?? 50
    )
    altSpeedUp = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .altSpeedUp)
        ?? snake.decodeIfPresent(Int.self, forKey: .altSpeedUp)
        ?? 50
    )
    altSpeedTimeEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .altSpeedTimeEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .altSpeedTimeEnabled)
      ?? false
    let rawBegin =
      try c.decodeIfPresent(Int.self, forKey: .altSpeedTimeBegin)
      ?? snake.decodeIfPresent(Int.self, forKey: .altSpeedTimeBegin)
      ?? 540
    altSpeedTimeBegin = min(max(0, rawBegin), 1439)
    let rawEnd =
      try c.decodeIfPresent(Int.self, forKey: .altSpeedTimeEnd)
      ?? snake.decodeIfPresent(Int.self, forKey: .altSpeedTimeEnd)
      ?? 1020
    altSpeedTimeEnd = min(max(0, rawEnd), 1439)
    let rawDay =
      try c.decodeIfPresent(Int.self, forKey: .altSpeedTimeDay)
      ?? snake.decodeIfPresent(Int.self, forKey: .altSpeedTimeDay)
      ?? AltSpeedScheduleDays.everyDay.rawValue
    altSpeedTimeDay = rawDay & AltSpeedScheduleDays.allMask
    seedRatioLimit =
      try c.decodeIfPresent(Double.self, forKey: .seedRatioLimit)
      ?? snake.decodeIfPresent(Double.self, forKey: .seedRatioLimit)
      ?? 2.0
    seedRatioLimited =
      try c.decodeIfPresent(Bool.self, forKey: .seedRatioLimited)
      ?? snake.decodeIfPresent(Bool.self, forKey: .seedRatioLimited)
      ?? false
    idleSeedingLimit =
      try c.decodeIfPresent(Int.self, forKey: .idleSeedingLimit)
      ?? snake.decodeIfPresent(Int.self, forKey: .idleSeedingLimit)
      ?? 30
    idleSeedingLimitEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .idleSeedingLimitEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .idleSeedingLimitEnabled)
      ?? false
    peerPortRandomOnStart =
      try c.decodeIfPresent(Bool.self, forKey: .peerPortRandomOnStart)
      ?? snake.decodeIfPresent(Bool.self, forKey: .peerPortRandomOnStart)
      ?? false
    portForwardingEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .portForwardingEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .portForwardingEnabled)
      ?? false
    utpEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .utpEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .utpEnabled)
      ?? true
    bittorrentProtocol = nil
    let rawEncryption = try c.decodeIfPresent(String.self, forKey: .encryption)
    encryption = PeerEncryptionMode(rpcValue: rawEncryption)
    peerLimitGlobal = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .peerLimitGlobal)
        ?? snake.decodeIfPresent(Int.self, forKey: .peerLimitGlobal)
        ?? 200
    )
    peerLimitPerTorrent = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .peerLimitPerTorrent)
        ?? snake.decodeIfPresent(Int.self, forKey: .peerLimitPerTorrent)
        ?? 50
    )
    downloadQueueEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .downloadQueueEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .downloadQueueEnabled)
      ?? true
    downloadQueueSize = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .downloadQueueSize)
        ?? snake.decodeIfPresent(Int.self, forKey: .downloadQueueSize)
        ?? 5
    )
    seedQueueEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .seedQueueEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .seedQueueEnabled)
      ?? false
    seedQueueSize = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .seedQueueSize)
        ?? snake.decodeIfPresent(Int.self, forKey: .seedQueueSize)
        ?? 10
    )
    incompleteDirEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .incompleteDirEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .incompleteDirEnabled)
      ?? false
    incompleteDir =
      try c.decodeIfPresent(String.self, forKey: .incompleteDir)
      ?? snake.decodeIfPresent(String.self, forKey: .incompleteDir)
      ?? ""
    renamePartialFiles =
      try c.decodeIfPresent(Bool.self, forKey: .renamePartialFiles)
      ?? snake.decodeIfPresent(Bool.self, forKey: .renamePartialFiles)
      ?? true
    cacheSizeMB = max(
      0,
      try c.decodeIfPresent(Int.self, forKey: .cacheSizeMB)
        ?? snake.decodeIfPresent(Int.self, forKey: .cacheSizeMB)
        ?? 4
    )
    diskCacheAutomatic = false
  }

  /// True when DHT, PEX, and LPD are all explicitly reported and disabled.
  public var isPTSafe: Bool {
    !dhtEnabled && !pexEnabled && !lpdEnabled && discoveryFlagsAvailability.allReported
  }

  /// True when the daemon supports torrent labels (`rpc-version >= 16`).
  public var supportsLabels: Bool {
    rpcVersion == 0 || rpcVersion >= 16
  }

  /// True when the daemon supports setting labels during `torrent-add` (`rpc-version >= 17`).
  public var supportsLabelsOnAdd: Bool {
    rpcVersion == 0 || rpcVersion >= 17
  }

  /// True when the daemon supports `trackerList` (`rpc-version >= 17`).
  public var supportsTrackerList: Bool {
    rpcVersion >= 17
  }

  /// Masked weekday schedule for Turtle Mode.
  public var altSpeedScheduleDays: AltSpeedScheduleDays {
    AltSpeedScheduleDays(rawValue: altSpeedTimeDay).masked
  }

  /// Active upload speed cap in KB/s considering Turtle Mode and global speed limits.
  public var effectiveUploadCapKBps: Int? {
    if altSpeedEnabled {
      return altSpeedUp
    }
    return speedLimitUpEnabled ? speedLimitUp : nil
  }

  /// Active download speed cap in KB/s considering Turtle Mode and global speed limits.
  public var effectiveDownloadCapKBps: Int? {
    if altSpeedEnabled {
      return altSpeedDown
    }
    return speedLimitDownEnabled ? speedLimitDown : nil
  }

  /// List of enabled peer discovery protocol names violating PT Safe Mode.
  public var unsafeProtocols: [String] {
    var list: [String] = []
    if dhtEnabled { list.append("DHT") }
    if pexEnabled { list.append("PEX") }
    if lpdEnabled { list.append("LPD") }
    return list
  }
}

/// Partial update payload sent to Transmission's `session-set` RPC.
public struct SessionUpdate: Encodable, Equatable, Sendable {
  /// Updated DHT enabled flag.
  public var dhtEnabled: Bool?
  /// Updated PEX enabled flag.
  public var pexEnabled: Bool?
  /// Updated LPD enabled flag.
  public var lpdEnabled: Bool?
  /// Updated default download directory.
  public var downloadDir: String?
  /// Updated global download cap enabled flag.
  public var speedLimitDownEnabled: Bool?
  /// Updated global download cap in KB/s.
  public var speedLimitDown: Int?
  /// Updated global upload cap enabled flag.
  public var speedLimitUpEnabled: Bool?
  /// Updated global upload cap in KB/s.
  public var speedLimitUp: Int?
  /// Updated Turtle Mode enabled flag.
  public var altSpeedEnabled: Bool?
  /// Updated Turtle Mode download cap in KB/s.
  public var altSpeedDown: Int?
  /// Updated Turtle Mode upload cap in KB/s.
  public var altSpeedUp: Int?
  /// Updated scheduled Turtle Mode enabled flag.
  public var altSpeedTimeEnabled: Bool?
  /// Updated scheduled Turtle Mode start minute.
  public var altSpeedTimeBegin: Int?
  /// Updated scheduled Turtle Mode end minute.
  public var altSpeedTimeEnd: Int?
  /// Updated scheduled Turtle Mode weekday bitmask.
  public var altSpeedTimeDay: Int?
  /// Updated peer port.
  public var peerPort: Int?
  /// Updated randomize peer port on startup flag.
  public var peerPortRandomOnStart: Bool?
  /// Updated port forwarding enabled flag.
  public var portForwardingEnabled: Bool?
  /// Updated uTP enabled flag.
  public var utpEnabled: Bool?
  /// Updated qBittorrent peer transport protocol mode (not sent to Transmission).
  public var bittorrentProtocol: BittorrentTransportProtocol?
  /// Updated peer encryption mode.
  public var encryption: PeerEncryptionMode?
  /// Updated global peer limit.
  public var peerLimitGlobal: Int?
  /// Updated per-torrent peer limit.
  public var peerLimitPerTorrent: Int?
  /// Updated download queue enabled flag.
  public var downloadQueueEnabled: Bool?
  /// Updated download queue size.
  public var downloadQueueSize: Int?
  /// Updated seed queue enabled flag.
  public var seedQueueEnabled: Bool?
  /// Updated seed queue size.
  public var seedQueueSize: Int?
  /// Updated incomplete directory enabled flag.
  public var incompleteDirEnabled: Bool?
  /// Updated incomplete directory path.
  public var incompleteDir: String?
  /// Updated rename partial `.part` files flag.
  public var renamePartialFiles: Bool?
  /// Updated disk cache size in MB.
  public var cacheSizeMB: Int?
  /// Updated qBittorrent automatic disk cache flag (`disk_cache = -1`; not sent to Transmission).
  public var diskCacheAutomatic: Bool?

  /// Creates a `SessionUpdate` with optional fields to modify.
  public init(
    dhtEnabled: Bool? = nil,
    pexEnabled: Bool? = nil,
    lpdEnabled: Bool? = nil,
    downloadDir: String? = nil,
    speedLimitDownEnabled: Bool? = nil,
    speedLimitDown: Int? = nil,
    speedLimitUpEnabled: Bool? = nil,
    speedLimitUp: Int? = nil,
    altSpeedEnabled: Bool? = nil,
    altSpeedDown: Int? = nil,
    altSpeedUp: Int? = nil,
    altSpeedTimeEnabled: Bool? = nil,
    altSpeedTimeBegin: Int? = nil,
    altSpeedTimeEnd: Int? = nil,
    altSpeedTimeDay: Int? = nil,
    peerPort: Int? = nil,
    peerPortRandomOnStart: Bool? = nil,
    portForwardingEnabled: Bool? = nil,
    utpEnabled: Bool? = nil,
    bittorrentProtocol: BittorrentTransportProtocol? = nil,
    encryption: PeerEncryptionMode? = nil,
    peerLimitGlobal: Int? = nil,
    peerLimitPerTorrent: Int? = nil,
    downloadQueueEnabled: Bool? = nil,
    downloadQueueSize: Int? = nil,
    seedQueueEnabled: Bool? = nil,
    seedQueueSize: Int? = nil,
    incompleteDirEnabled: Bool? = nil,
    incompleteDir: String? = nil,
    renamePartialFiles: Bool? = nil,
    cacheSizeMB: Int? = nil,
    diskCacheAutomatic: Bool? = nil
  ) {
    self.dhtEnabled = dhtEnabled
    self.pexEnabled = pexEnabled
    self.lpdEnabled = lpdEnabled
    self.downloadDir = downloadDir
    self.speedLimitDownEnabled = speedLimitDownEnabled
    self.speedLimitDown = speedLimitDown
    self.speedLimitUpEnabled = speedLimitUpEnabled
    self.speedLimitUp = speedLimitUp
    self.altSpeedEnabled = altSpeedEnabled
    self.altSpeedDown = altSpeedDown
    self.altSpeedUp = altSpeedUp
    self.altSpeedTimeEnabled = altSpeedTimeEnabled
    self.altSpeedTimeBegin = altSpeedTimeBegin
    self.altSpeedTimeEnd = altSpeedTimeEnd
    self.altSpeedTimeDay = altSpeedTimeDay
    self.peerPort = peerPort
    self.peerPortRandomOnStart = peerPortRandomOnStart
    self.portForwardingEnabled = portForwardingEnabled
    self.utpEnabled = utpEnabled
    self.bittorrentProtocol = bittorrentProtocol
    self.encryption = encryption
    self.peerLimitGlobal = peerLimitGlobal
    self.peerLimitPerTorrent = peerLimitPerTorrent
    self.downloadQueueEnabled = downloadQueueEnabled
    self.downloadQueueSize = downloadQueueSize
    self.seedQueueEnabled = seedQueueEnabled
    self.seedQueueSize = seedQueueSize
    self.incompleteDirEnabled = incompleteDirEnabled
    self.incompleteDir = incompleteDir
    self.renamePartialFiles = renamePartialFiles
    self.cacheSizeMB = cacheSizeMB
    self.diskCacheAutomatic = diskCacheAutomatic
  }

  enum CodingKeys: String, CodingKey {
    case dhtEnabled = "dht-enabled"
    case pexEnabled = "pex-enabled"
    case lpdEnabled = "lpd-enabled"
    case downloadDir = "download-dir"
    case speedLimitDownEnabled = "speed-limit-down-enabled"
    case speedLimitDown = "speed-limit-down"
    case speedLimitUpEnabled = "speed-limit-up-enabled"
    case speedLimitUp = "speed-limit-up"
    case altSpeedEnabled = "alt-speed-enabled"
    case altSpeedDown = "alt-speed-down"
    case altSpeedUp = "alt-speed-up"
    case altSpeedTimeEnabled = "alt-speed-time-enabled"
    case altSpeedTimeBegin = "alt-speed-time-begin"
    case altSpeedTimeEnd = "alt-speed-time-end"
    case altSpeedTimeDay = "alt-speed-time-day"
    case peerPort = "peer-port"
    case peerPortRandomOnStart = "peer-port-random-on-start"
    case portForwardingEnabled = "port-forwarding-enabled"
    case utpEnabled = "utp-enabled"
    case encryption
    case peerLimitGlobal = "peer-limit-global"
    case peerLimitPerTorrent = "peer-limit-per-torrent"
    case downloadQueueEnabled = "download-queue-enabled"
    case downloadQueueSize = "download-queue-size"
    case seedQueueEnabled = "seed-queue-enabled"
    case seedQueueSize = "seed-queue-size"
    case incompleteDirEnabled = "incomplete-dir-enabled"
    case incompleteDir = "incomplete-dir"
    case renamePartialFiles = "rename-partial-files"
    case cacheSizeMB = "cache-size-mb"
  }

  /// Valid peer port range (`1...65_535`).
  public static let peerPortRange = 1...65_535
  /// Valid peer limit range (`1...65_535`).
  public static let peerLimitRange = 1...65_535
  /// Valid non-zero queue size range (`1...10_000`).
  public static let queueSizeRange = 1...10_000
  /// Maximum queue size (`10_000`).
  public static let maxQueueSize = 10_000
  /// Valid disk cache range in MB (`0...4_096`).
  public static let cacheSizeMBRange = 0...4_096

  /// Update payload enforcing PT Safe Mode by disabling DHT, PEX, and LPD.
  public static var ptSafeMode: SessionUpdate {
    SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
  }
}

/// Result returned by `torrent-add` RPC calls.
public struct AddTorrentResult: Hashable, Sendable {
  /// Canonical hash-based torrent identifier (or synthetic fallback if hashString is empty).
  public let id: TorrentID
  /// Backend-local Transmission numeric torrent ID.
  public let transmissionID: Int
  /// Display name reported by Transmission.
  public let name: String
  /// Infohash string returned by Transmission.
  public let hashString: String
  /// True when the torrent was already present on the daemon.
  public let isDuplicate: Bool

  /// Creates an `AddTorrentResult`.
  public init(
    id: TorrentID,
    transmissionID: Int,
    name: String,
    hashString: String,
    isDuplicate: Bool
  ) {
    self.id = id
    self.transmissionID = transmissionID
    self.name = name
    self.hashString = hashString
    self.isDuplicate = isDuplicate
  }
}

/// Free disk space query result from Transmission's `free-space` RPC.
public struct FreeSpaceResult: Decodable, Hashable, Sendable {
  /// Queried filesystem path on the daemon host.
  public let path: String
  /// Available free bytes (`-1` when unknown).
  public let sizeBytes: Int64
  /// Total filesystem size in bytes when reported.
  public let totalSize: Int64?

  private enum CodingKeys: String, CodingKey {
    case path
    case sizeBytes = "size-bytes"
    case sizeBytesSnake = "size_bytes"
    case totalSize = "total_size"
    case totalSizeHyphen = "total-size"
  }

  /// Creates a `FreeSpaceResult`.
  public init(path: String, sizeBytes: Int64, totalSize: Int64? = nil) {
    self.path = path
    self.sizeBytes = sizeBytes
    if let totalSize, totalSize > 0 {
      self.totalSize = totalSize
    } else {
      self.totalSize = nil
    }
  }

  /// Decodes a `free-space` RPC response supporting both kebab-case and snake_case keys.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let decodedPath = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
    let decodedSize =
      try c.decodeIfPresent(Int64.self, forKey: .sizeBytes)
      ?? c.decodeIfPresent(Int64.self, forKey: .sizeBytesSnake)
      ?? -1
    let rawTotal =
      try c.decodeIfPresent(Int64.self, forKey: .totalSize)
      ?? c.decodeIfPresent(Int64.self, forKey: .totalSizeHyphen)
    self.init(path: decodedPath, sizeBytes: decodedSize, totalSize: rawTotal)
  }

  /// True when `sizeBytes` is non-negative.
  public var hasKnownFreeSpace: Bool {
    sizeBytes >= 0
  }

  /// Returns true when available space covers `requiredBytes` (or space is unknown).
  public func hasSufficientSpace(for requiredBytes: Int64) -> Bool {
    guard sizeBytes >= 0, requiredBytes > 0 else { return true }
    return sizeBytes >= requiredBytes
  }

  /// Returns missing bytes if available space is less than `requiredBytes`.
  public func shortfallBytes(for requiredBytes: Int64) -> Int64 {
    guard sizeBytes >= 0, requiredBytes > sizeBytes else { return 0 }
    return requiredBytes - sizeBytes
  }
}
