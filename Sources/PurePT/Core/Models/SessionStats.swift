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
  let seedRatioLimit: Double
  let seedRatioLimited: Bool
  let idleSeedingLimit: Int
  let idleSeedingLimitEnabled: Bool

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
    case seedRatioLimit
    case seedRatioLimited
    case idleSeedingLimit = "idle-seeding-limit"
    case idleSeedingLimitEnabled = "idle-seeding-limit-enabled"
  }

  private enum DecodeKeys: String, CodingKey {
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
    case seedRatioLimit
    case seedRatioLimitSnake = "seed_ratio_limit"
    case seedRatioLimited
    case seedRatioLimitedSnake = "seed_ratio_limited"
    case idleSeedingLimit = "idle-seeding-limit"
    case idleSeedingLimitSnake = "idle_seeding_limit"
    case idleSeedingLimitEnabled = "idle-seeding-limit-enabled"
    case idleSeedingLimitEnabledSnake = "idle_seeding_limit_enabled"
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
    seedRatioLimit: Double = 2.0,
    seedRatioLimited: Bool = false,
    idleSeedingLimit: Int = 30,
    idleSeedingLimitEnabled: Bool = false
  ) {
    self.version = version
    self.rpcVersion = rpcVersion
    self.downloadDir = downloadDir
    self.dhtEnabled = dhtEnabled
    self.pexEnabled = pexEnabled
    self.lpdEnabled = lpdEnabled
    self.peerPort = peerPort
    self.speedLimitDownEnabled = speedLimitDownEnabled
    self.speedLimitDown = speedLimitDown
    self.speedLimitUpEnabled = speedLimitUpEnabled
    self.speedLimitUp = speedLimitUp
    self.altSpeedEnabled = altSpeedEnabled
    self.seedRatioLimit = seedRatioLimit
    self.seedRatioLimited = seedRatioLimited
    self.idleSeedingLimit = idleSeedingLimit
    self.idleSeedingLimitEnabled = idleSeedingLimitEnabled
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: DecodeKeys.self)
    version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
    rpcVersion = try c.decodeIfPresent(Int.self, forKey: .rpcVersion) ?? 0
    downloadDir = try c.decodeIfPresent(String.self, forKey: .downloadDir) ?? ""
    dhtEnabled = try c.decodeIfPresent(Bool.self, forKey: .dhtEnabled) ?? false
    pexEnabled = try c.decodeIfPresent(Bool.self, forKey: .pexEnabled) ?? false
    lpdEnabled = try c.decodeIfPresent(Bool.self, forKey: .lpdEnabled) ?? false
    peerPort = try c.decodeIfPresent(Int.self, forKey: .peerPort) ?? 51413
    speedLimitDownEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .speedLimitDownEnabled) ?? false
    speedLimitDown = try c.decodeIfPresent(Int.self, forKey: .speedLimitDown) ?? 0
    speedLimitUpEnabled = try c.decodeIfPresent(Bool.self, forKey: .speedLimitUpEnabled) ?? false
    speedLimitUp = try c.decodeIfPresent(Int.self, forKey: .speedLimitUp) ?? 0
    altSpeedEnabled = try c.decodeIfPresent(Bool.self, forKey: .altSpeedEnabled) ?? false
    seedRatioLimit =
      try c.decodeIfPresent(Double.self, forKey: .seedRatioLimit)
      ?? c.decodeIfPresent(Double.self, forKey: .seedRatioLimitSnake)
      ?? 2.0
    seedRatioLimited =
      try c.decodeIfPresent(Bool.self, forKey: .seedRatioLimited)
      ?? c.decodeIfPresent(Bool.self, forKey: .seedRatioLimitedSnake)
      ?? false
    idleSeedingLimit =
      try c.decodeIfPresent(Int.self, forKey: .idleSeedingLimit)
      ?? c.decodeIfPresent(Int.self, forKey: .idleSeedingLimitSnake)
      ?? 30
    idleSeedingLimitEnabled =
      try c.decodeIfPresent(Bool.self, forKey: .idleSeedingLimitEnabled)
      ?? c.decodeIfPresent(Bool.self, forKey: .idleSeedingLimitEnabledSnake)
      ?? false
  }

  var isPTSafe: Bool {
    !dhtEnabled && !pexEnabled && !lpdEnabled
  }

  var unsafeProtocols: [String] {
    var list: [String] = []
    if dhtEnabled { list.append("DHT") }
    if pexEnabled { list.append("PEX") }
    if lpdEnabled { list.append("LPD") }
    return list
  }
}

struct SessionUpdate: Encodable, Sendable {
  var dhtEnabled: Bool?
  var pexEnabled: Bool?
  var lpdEnabled: Bool?
  var downloadDir: String?
  var speedLimitDownEnabled: Bool?
  var speedLimitDown: Int?
  var speedLimitUpEnabled: Bool?
  var speedLimitUp: Int?
  var altSpeedEnabled: Bool?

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
  }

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
