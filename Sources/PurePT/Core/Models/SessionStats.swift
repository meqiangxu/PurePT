import Foundation

struct UsageStats: Codable, Hashable, Sendable {
  let uploadedBytes: Int64
  let downloadedBytes: Int64
  let filesAdded: Int
  let sessionCount: Int
  let secondsActive: Int64

  enum CodingKeys: String, CodingKey {
    case uploadedBytes, downloadedBytes, filesAdded, sessionCount, secondsActive
  }

  init(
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

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    uploadedBytes = try c.decodeIfPresent(Int64.self, forKey: .uploadedBytes) ?? 0
    downloadedBytes = try c.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
    filesAdded = try c.decodeIfPresent(Int.self, forKey: .filesAdded) ?? 0
    sessionCount = try c.decodeIfPresent(Int.self, forKey: .sessionCount) ?? 0
    secondsActive = try c.decodeIfPresent(Int64.self, forKey: .secondsActive) ?? 0
  }

  var ratio: Double {
    guard downloadedBytes > 0 else { return uploadedBytes > 0 ? -2 : 0 }
    return Double(uploadedBytes) / Double(downloadedBytes)
  }
}

struct SessionStats: Codable, Hashable, Sendable {
  let activeTorrentCount: Int
  let downloadSpeed: Int64
  let pausedTorrentCount: Int
  let torrentCount: Int
  let uploadSpeed: Int64
  let cumulativeStats: UsageStats
  let currentStats: UsageStats

  enum CodingKeys: String, CodingKey {
    case activeTorrentCount
    case downloadSpeed
    case pausedTorrentCount
    case torrentCount
    case uploadSpeed
    case cumulativeStats = "cumulative-stats"
    case currentStats = "current-stats"
  }

  init(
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

  init(from decoder: Decoder) throws {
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

struct AltSpeedScheduleDays: OptionSet, Codable, Hashable, Sendable {
  let rawValue: Int

  static let sunday = AltSpeedScheduleDays(rawValue: 1 << 0)
  static let monday = AltSpeedScheduleDays(rawValue: 1 << 1)
  static let tuesday = AltSpeedScheduleDays(rawValue: 1 << 2)
  static let wednesday = AltSpeedScheduleDays(rawValue: 1 << 3)
  static let thursday = AltSpeedScheduleDays(rawValue: 1 << 4)
  static let friday = AltSpeedScheduleDays(rawValue: 1 << 5)
  static let saturday = AltSpeedScheduleDays(rawValue: 1 << 6)

  static let weekdays: AltSpeedScheduleDays = [
    .monday, .tuesday, .wednesday, .thursday, .friday,
  ]
  static let weekends: AltSpeedScheduleDays = [.sunday, .saturday]
  static let everyDay: AltSpeedScheduleDays = [
    .sunday, .monday, .tuesday, .wednesday, .thursday, .friday, .saturday,
  ]

  static let allMask = 127

  static let orderedDays: [(day: AltSpeedScheduleDays, shortName: String)] = [
    (.sunday, "Sun"),
    (.monday, "Mon"),
    (.tuesday, "Tue"),
    (.wednesday, "Wed"),
    (.thursday, "Thu"),
    (.friday, "Fri"),
    (.saturday, "Sat"),
  ]

  var masked: AltSpeedScheduleDays {
    AltSpeedScheduleDays(rawValue: rawValue & Self.allMask)
  }

  var summaryLabel: String {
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

enum PeerEncryptionMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
  case required
  case preferred
  case tolerated

  var id: String { rawValue }

  var label: String {
    switch self {
    case .required:
      return L10n.string("Required")
    case .preferred:
      return L10n.string("Preferred")
    case .tolerated:
      return L10n.string("Tolerated")
    }
  }

  var subtitle: String {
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

  init(rpcValue: String?) {
    let normalized =
      rpcValue?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    self = PeerEncryptionMode(rawValue: normalized) ?? .preferred
  }
}

struct SessionConfig: Codable, Hashable, Sendable {
  let version: String
  let rpcVersion: Int
  let downloadDir: String
  let dhtEnabled: Bool
  let pexEnabled: Bool
  let lpdEnabled: Bool
  let peerPort: Int
  let speedLimitDownEnabled: Bool
  let speedLimitDown: Int
  let speedLimitUpEnabled: Bool
  let speedLimitUp: Int
  let altSpeedEnabled: Bool
  let altSpeedDown: Int
  let altSpeedUp: Int
  let altSpeedTimeEnabled: Bool
  let altSpeedTimeBegin: Int
  let altSpeedTimeEnd: Int
  let altSpeedTimeDay: Int
  let seedRatioLimit: Double
  let seedRatioLimited: Bool
  let idleSeedingLimit: Int
  let idleSeedingLimitEnabled: Bool
  let peerPortRandomOnStart: Bool
  let portForwardingEnabled: Bool
  let utpEnabled: Bool
  let encryption: PeerEncryptionMode
  let peerLimitGlobal: Int
  let peerLimitPerTorrent: Int
  let downloadQueueEnabled: Bool
  let downloadQueueSize: Int
  let seedQueueEnabled: Bool
  let seedQueueSize: Int
  let incompleteDirEnabled: Bool
  let incompleteDir: String
  let renamePartialFiles: Bool
  let cacheSizeMB: Int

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

  init(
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
    cacheSizeMB: Int = 4
  ) {
    self.version = version
    self.rpcVersion = rpcVersion
    self.downloadDir = downloadDir
    self.dhtEnabled = dhtEnabled
    self.pexEnabled = pexEnabled
    self.lpdEnabled = lpdEnabled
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
  }

  init(from decoder: Decoder) throws {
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
    dhtEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .dhtEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .dhtEnabled)
      ?? true
    pexEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .pexEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .pexEnabled)
      ?? true
    lpdEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .lpdEnabled)
      ?? snake.decodeIfPresent(Bool.self, forKey: .lpdEnabled)
      ?? true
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
  }

  var isPTSafe: Bool {
    !dhtEnabled && !pexEnabled && !lpdEnabled
  }

  var supportsLabels: Bool {
    rpcVersion == 0 || rpcVersion >= 16
  }

  var supportsLabelsOnAdd: Bool {
    rpcVersion == 0 || rpcVersion >= 17
  }

  var supportsTrackerList: Bool {
    rpcVersion >= 17
  }

  var altSpeedScheduleDays: AltSpeedScheduleDays {
    AltSpeedScheduleDays(rawValue: altSpeedTimeDay).masked
  }

  var effectiveUploadCapKBps: Int? {
    if altSpeedEnabled {
      return altSpeedUp
    }
    return speedLimitUpEnabled ? speedLimitUp : nil
  }

  var effectiveDownloadCapKBps: Int? {
    if altSpeedEnabled {
      return altSpeedDown
    }
    return speedLimitDownEnabled ? speedLimitDown : nil
  }

  var unsafeProtocols: [String] {
    var list: [String] = []
    if dhtEnabled { list.append("DHT") }
    if pexEnabled { list.append("PEX") }
    if lpdEnabled { list.append("LPD") }
    return list
  }
}

struct SessionUpdate: Encodable, Equatable, Sendable {
  var dhtEnabled: Bool?
  var pexEnabled: Bool?
  var lpdEnabled: Bool?
  var downloadDir: String?
  var speedLimitDownEnabled: Bool?
  var speedLimitDown: Int?
  var speedLimitUpEnabled: Bool?
  var speedLimitUp: Int?
  var altSpeedEnabled: Bool?
  var altSpeedDown: Int?
  var altSpeedUp: Int?
  var altSpeedTimeEnabled: Bool?
  var altSpeedTimeBegin: Int?
  var altSpeedTimeEnd: Int?
  var altSpeedTimeDay: Int?
  var peerPort: Int?
  var peerPortRandomOnStart: Bool?
  var portForwardingEnabled: Bool?
  var utpEnabled: Bool?
  var encryption: PeerEncryptionMode?
  var peerLimitGlobal: Int?
  var peerLimitPerTorrent: Int?
  var downloadQueueEnabled: Bool?
  var downloadQueueSize: Int?
  var seedQueueEnabled: Bool?
  var seedQueueSize: Int?
  var incompleteDirEnabled: Bool?
  var incompleteDir: String?
  var renamePartialFiles: Bool?
  var cacheSizeMB: Int?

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

  static let peerPortRange = 1...65_535
  static let peerLimitRange = 1...65_535
  static let queueSizeRange = 1...10_000
  static let maxQueueSize = 10_000
  static let cacheSizeMBRange = 0...4_096

  static var ptSafeMode: SessionUpdate {
    SessionUpdate(dhtEnabled: false, pexEnabled: false, lpdEnabled: false)
  }
}

struct AddTorrentResult: Hashable, Sendable {
  let id: Int
  let name: String
  let hashString: String
  let isDuplicate: Bool
}

struct FreeSpaceResult: Decodable, Hashable, Sendable {
  let path: String
  let sizeBytes: Int64
  let totalSize: Int64?

  private enum CodingKeys: String, CodingKey {
    case path
    case sizeBytes = "size-bytes"
    case sizeBytesSnake = "size_bytes"
    case totalSize = "total_size"
    case totalSizeHyphen = "total-size"
  }

  init(path: String, sizeBytes: Int64, totalSize: Int64? = nil) {
    self.path = path
    self.sizeBytes = sizeBytes
    if let totalSize, totalSize > 0 {
      self.totalSize = totalSize
    } else {
      self.totalSize = nil
    }
  }

  init(from decoder: Decoder) throws {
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

  var hasKnownFreeSpace: Bool {
    sizeBytes >= 0
  }

  func hasSufficientSpace(for requiredBytes: Int64) -> Bool {
    guard sizeBytes >= 0, requiredBytes > 0 else { return true }
    return sizeBytes >= requiredBytes
  }

  func shortfallBytes(for requiredBytes: Int64) -> Int64 {
    guard sizeBytes >= 0, requiredBytes > sizeBytes else { return 0 }
    return requiredBytes - sizeBytes
  }
}
