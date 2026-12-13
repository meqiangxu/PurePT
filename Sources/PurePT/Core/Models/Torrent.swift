import Foundation

enum TorrentStatus: Int, Codable, Hashable, Sendable {
  case stopped = 0
  case checkWait = 1
  case check = 2
  case downloadWait = 3
  case download = 4
  case seedWait = 5
  case seed = 6

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = TorrentStatus(rawValue: raw) ?? .stopped
  }

  var label: String {
    switch self {
    case .stopped: return L10n.string("Paused")
    case .checkWait: return L10n.string("Queued to Verify")
    case .check: return L10n.string("Verifying")
    case .downloadWait: return L10n.string("Queued")
    case .download: return L10n.string("Downloading")
    case .seedWait: return L10n.string("Queued to Seed")
    case .seed: return L10n.string("Seeding")
    }
  }

  var symbolName: String {
    switch self {
    case .stopped: return "pause.circle.fill"
    case .checkWait, .check: return "magnifyingglass.circle.fill"
    case .downloadWait, .download: return "arrow.down.circle.fill"
    case .seedWait, .seed: return "arrow.up.circle.fill"
    }
  }

  var isPaused: Bool { self == .stopped }
  var isDownloadingGroup: Bool {
    self == .download || self == .downloadWait || self == .check || self == .checkWait
  }
  var isSeedingGroup: Bool { self == .seed || self == .seedWait }
}

enum SeedLimitMode: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case global = 0
  case single = 1
  case unlimited = 2

  var id: Int { rawValue }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = SeedLimitMode(rawValue: raw) ?? .global
  }

  var label: String {
    switch self {
    case .global: return L10n.string("Global")
    case .single: return L10n.string("Custom")
    case .unlimited: return L10n.string("Unlimited")
    }
  }
}

enum TorrentBandwidthPriority: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case low = -1
  case normal = 0
  case high = 1

  var id: Int { rawValue }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = TorrentBandwidthPriority(rawValue: raw) ?? .normal
  }

  var label: String {
    switch self {
    case .low: return L10n.string("Low")
    case .normal: return L10n.string("Normal")
    case .high: return L10n.string("High")
    }
  }

  var symbolName: String {
    switch self {
    case .low: return "arrow.down.circle"
    case .normal: return "equal.circle"
    case .high: return "arrow.up.circle"
    }
  }
}

enum TorrentFilePriority: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  case high = 1
  case normal = 0
  case low = -1

  var id: Int { rawValue }

  init(rawPriority: Int) {
    if rawPriority > 0 {
      self = .high
    } else if rawPriority < 0 {
      self = .low
    } else {
      self = .normal
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self.init(rawPriority: raw)
  }

  var label: String {
    switch self {
    case .high: return L10n.string("High")
    case .normal: return L10n.string("Normal")
    case .low: return L10n.string("Low")
    }
  }

  var symbolName: String {
    switch self {
    case .high: return "arrow.up.circle"
    case .normal: return "equal.circle"
    case .low: return "arrow.down.circle"
    }
  }
}

enum TorrentQueueAction: String, CaseIterable, Identifiable, Hashable, Sendable {
  case moveToTop = "queue-move-top"
  case moveUp = "queue-move-up"
  case moveDown = "queue-move-down"
  case moveToBottom = "queue-move-bottom"

  var id: String { rawValue }

  var label: String {
    switch self {
    case .moveToTop: return L10n.string("Move to Top")
    case .moveUp: return L10n.string("Move Up")
    case .moveDown: return L10n.string("Move Down")
    case .moveToBottom: return L10n.string("Move to Bottom")
    }
  }

  var compactLabel: String {
    switch self {
    case .moveToTop: return L10n.string("Top")
    case .moveUp: return L10n.string("Up")
    case .moveDown: return L10n.string("Down")
    case .moveToBottom: return L10n.string("Bottom")
    }
  }

  var symbolName: String {
    switch self {
    case .moveToTop: return "arrow.up.to.line"
    case .moveUp: return "arrow.up"
    case .moveDown: return "arrow.down"
    case .moveToBottom: return "arrow.down.to.line"
    }
  }

  var noticePhrase: String {
    switch self {
    case .moveToTop: return L10n.string("to top of queue")
    case .moveUp: return L10n.string("up in queue")
    case .moveDown: return L10n.string("down in queue")
    case .moveToBottom: return L10n.string("to bottom of queue")
    }
  }
}

enum TorrentQueueOrderPlanner {
  static func reorderedQueuePositions(
    torrents: [Torrent],
    targetIDs: Set<Int>,
    action: TorrentQueueAction
  ) -> [Int: Int] {
    guard !torrents.isEmpty, !targetIDs.isEmpty else { return [:] }
    var orderedIDs =
      torrents
      .sorted { ($0.queuePosition, $0.id) < ($1.queuePosition, $1.id) }
      .map(\.id)

    switch action {
    case .moveToTop:
      let targets = orderedIDs.filter { targetIDs.contains($0) }
      let others = orderedIDs.filter { !targetIDs.contains($0) }
      orderedIDs = targets + others
    case .moveToBottom:
      let targets = orderedIDs.filter { targetIDs.contains($0) }
      let others = orderedIDs.filter { !targetIDs.contains($0) }
      orderedIDs = others + targets
    case .moveUp:
      if orderedIDs.count > 1 {
        for index in 1..<orderedIDs.count {
          if targetIDs.contains(orderedIDs[index]) && !targetIDs.contains(orderedIDs[index - 1]) {
            orderedIDs.swapAt(index - 1, index)
          }
        }
      }
    case .moveDown:
      if orderedIDs.count > 1 {
        for index in stride(from: orderedIDs.count - 2, through: 0, by: -1) {
          if targetIDs.contains(orderedIDs[index]) && !targetIDs.contains(orderedIDs[index + 1]) {
            orderedIDs.swapAt(index, index + 1)
          }
        }
      }
    }

    var positions: [Int: Int] = [:]
    positions.reserveCapacity(orderedIDs.count)
    for (index, id) in orderedIDs.enumerated() {
      positions[id] = index
    }
    return positions
  }
}

struct TrackerStat: Codable, Identifiable, Hashable, Sendable {
  let id: Int
  let announce: String
  let scrape: String
  let host: String
  let tier: Int
  let lastAnnounceSucceeded: Bool
  let lastAnnounceResult: String
  let lastAnnounceTime: TimeInterval
  let lastAnnouncePeerCount: Int
  let nextAnnounceTime: TimeInterval
  let seederCount: Int
  let leecherCount: Int
  let downloadCount: Int
  let hasAnnounced: Bool
  let announceState: Int

  enum CodingKeys: String, CodingKey {
    case id, announce, scrape, host, tier
    case lastAnnounceSucceeded, lastAnnounceResult, lastAnnounceTime, lastAnnouncePeerCount
    case nextAnnounceTime, seederCount, leecherCount, downloadCount, hasAnnounced, announceState
  }

  init(
    id: Int,
    announce: String,
    scrape: String = "",
    host: String = "",
    tier: Int = 0,
    lastAnnounceSucceeded: Bool = true,
    lastAnnounceResult: String = "",
    lastAnnounceTime: TimeInterval = 0,
    lastAnnouncePeerCount: Int = 0,
    nextAnnounceTime: TimeInterval = 0,
    seederCount: Int = -1,
    leecherCount: Int = -1,
    downloadCount: Int = -1,
    hasAnnounced: Bool = false,
    announceState: Int = 0
  ) {
    self.id = id
    self.announce = announce
    self.scrape = scrape
    self.host = host
    self.tier = tier
    self.lastAnnounceSucceeded = lastAnnounceSucceeded
    self.lastAnnounceResult = lastAnnounceResult
    self.lastAnnounceTime = lastAnnounceTime
    self.lastAnnouncePeerCount = lastAnnouncePeerCount
    self.nextAnnounceTime = nextAnnounceTime
    self.seederCount = seederCount
    self.leecherCount = leecherCount
    self.downloadCount = downloadCount
    self.hasAnnounced = hasAnnounced
    self.announceState = announceState
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(Int.self, forKey: .id) ?? 0
    announce = try c.decodeIfPresent(String.self, forKey: .announce) ?? ""
    scrape = try c.decodeIfPresent(String.self, forKey: .scrape) ?? ""
    host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
    tier = try c.decodeIfPresent(Int.self, forKey: .tier) ?? 0
    lastAnnounceSucceeded =
      try c.decodeIfPresent(Bool.self, forKey: .lastAnnounceSucceeded) ?? false
    lastAnnounceResult = try c.decodeIfPresent(String.self, forKey: .lastAnnounceResult) ?? ""
    lastAnnounceTime = try c.decodeIfPresent(TimeInterval.self, forKey: .lastAnnounceTime) ?? 0
    lastAnnouncePeerCount = try c.decodeIfPresent(Int.self, forKey: .lastAnnouncePeerCount) ?? 0
    nextAnnounceTime = try c.decodeIfPresent(TimeInterval.self, forKey: .nextAnnounceTime) ?? 0
    seederCount = try c.decodeIfPresent(Int.self, forKey: .seederCount) ?? -1
    leecherCount = try c.decodeIfPresent(Int.self, forKey: .leecherCount) ?? -1
    downloadCount = try c.decodeIfPresent(Int.self, forKey: .downloadCount) ?? -1
    hasAnnounced = try c.decodeIfPresent(Bool.self, forKey: .hasAnnounced) ?? false
    announceState = try c.decodeIfPresent(Int.self, forKey: .announceState) ?? 0
  }

  var displayHost: String {
    let fromAnnounce = TrackerHitAndRunOverride.normalizeHost(announce)
    if !fromAnnounce.isEmpty {
      return fromAnnounce
    }
    let fromHost = TrackerHitAndRunOverride.normalizeHost(host)
    if !fromHost.isEmpty {
      return fromHost
    }
    if let url = URL(string: announce), let urlHost = url.host, !urlHost.isEmpty {
      return urlHost.lowercased()
    }
    if let url = URL(string: host), let urlHost = url.host, !urlHost.isEmpty {
      return urlHost.lowercased()
    }
    return host.isEmpty ? redactedAnnounceURL : SensitiveTextRedactor.redactTrackerURL(host)
  }

  var redactedAnnounceURL: String {
    SensitiveTextRedactor.redactTrackerURL(announce)
  }

  var redactedLastAnnounceResult: String {
    let trimmed = lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
    return SensitiveTextRedactor.redactSensitiveText(trimmed)
  }

  var announceStateLabel: String {
    switch announceState {
    case 0: return L10n.string("Inactive")
    case 1: return L10n.string("Waiting")
    case 2: return L10n.string("Queued")
    case 3: return L10n.string("Active")
    default: return L10n.string("Unknown")
    }
  }
}

struct TorrentFile: Codable, Hashable, Sendable {
  let name: String
  let length: Int64
  let bytesCompleted: Int64

  enum CodingKeys: String, CodingKey {
    case name, length, bytesCompleted
  }

  init(name: String, length: Int64, bytesCompleted: Int64) {
    self.name = name
    self.length = length
    self.bytesCompleted = bytesCompleted
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    length = try c.decodeIfPresent(Int64.self, forKey: .length) ?? 0
    bytesCompleted = try c.decodeIfPresent(Int64.self, forKey: .bytesCompleted) ?? 0
  }
}

struct TorrentFileStat: Codable, Hashable, Sendable {
  let bytesCompleted: Int64
  let wanted: Bool
  let priority: Int

  enum CodingKeys: String, CodingKey {
    case bytesCompleted, wanted, priority
  }

  init(bytesCompleted: Int64 = 0, wanted: Bool = true, priority: Int = 0) {
    self.bytesCompleted = bytesCompleted
    self.wanted = wanted
    self.priority = priority
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    bytesCompleted = try c.decodeIfPresent(Int64.self, forKey: .bytesCompleted) ?? 0
    wanted = try c.decodeIfPresent(Bool.self, forKey: .wanted) ?? true
    priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
  }

  func updating(wanted: Bool? = nil, priority: Int? = nil) -> TorrentFileStat {
    TorrentFileStat(
      bytesCompleted: bytesCompleted,
      wanted: wanted ?? self.wanted,
      priority: priority ?? self.priority
    )
  }
}

struct TorrentFileEntry: Identifiable, Hashable, Sendable {
  let id: Int
  let name: String
  let length: Int64
  let bytesCompleted: Int64
  let wanted: Bool
  let priority: Int

  var filePriority: TorrentFilePriority {
    TorrentFilePriority(rawPriority: priority)
  }

  var progress: Double {
    guard length > 0 else { return 1.0 }
    return min(max(Double(bytesCompleted) / Double(length), 0), 1)
  }

  var isCompleted: Bool {
    length >= 0 && bytesCompleted >= length
  }
}

struct TorrentPeer: Codable, Identifiable, Hashable, Sendable {
  let address: String
  let port: Int
  let clientName: String
  let progress: Double
  let rateToClient: Int64
  let rateToPeer: Int64
  let flagStr: String
  let isEncrypted: Bool
  let isUTP: Bool

  var id: String { "\(address):\(port)" }

  enum CodingKeys: String, CodingKey {
    case address, port, clientName, progress, rateToClient, rateToPeer, flagStr, isEncrypted, isUTP
  }

  init(
    address: String,
    port: Int,
    clientName: String,
    progress: Double,
    rateToClient: Int64,
    rateToPeer: Int64,
    flagStr: String = "",
    isEncrypted: Bool = false,
    isUTP: Bool = false
  ) {
    self.address = address
    self.port = port
    self.clientName = clientName
    self.progress = progress
    self.rateToClient = rateToClient
    self.rateToPeer = rateToPeer
    self.flagStr = flagStr
    self.isEncrypted = isEncrypted
    self.isUTP = isUTP
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    address = try c.decodeIfPresent(String.self, forKey: .address) ?? ""
    port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 0
    clientName = try c.decodeIfPresent(String.self, forKey: .clientName) ?? "Unknown"
    progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
    rateToClient = try c.decodeIfPresent(Int64.self, forKey: .rateToClient) ?? 0
    rateToPeer = try c.decodeIfPresent(Int64.self, forKey: .rateToPeer) ?? 0
    flagStr = try c.decodeIfPresent(String.self, forKey: .flagStr) ?? ""
    isEncrypted = try c.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
    isUTP = try c.decodeIfPresent(Bool.self, forKey: .isUTP) ?? false
  }
}

struct Torrent: Codable, Identifiable, Hashable, Sendable {
  let id: Int
  let name: String
  let status: TorrentStatus
  let percentDone: Double
  let totalSize: Int64
  let leftUntilDone: Int64
  let rateDownload: Int64
  let rateUpload: Int64
  let uploadRatio: Double
  let uploadedEver: Int64
  let downloadedEver: Int64
  let eta: Int64
  let error: Int
  let errorString: String
  let downloadDir: String
  let addedDate: TimeInterval
  let trackerStats: [TrackerStat]
  let files: [TorrentFile]
  let fileStats: [TorrentFileStat]
  let labels: [String]

  // Optional extended inspector fields
  let hashString: String
  let isPrivate: Bool
  let sizeWhenDone: Int64
  let recheckProgress: Double
  let peersConnected: Int
  let peersSendingToUs: Int
  let peersGettingFromUs: Int
  let peers: [TorrentPeer]
  let pieces: String?
  let pieceCount: Int
  let pieceSize: Int64

  // Seeding duration, completion timestamps, and daemon stop-seeding targets
  let secondsSeeding: Int64
  let secondsDownloading: Int64
  let doneDate: TimeInterval
  let activityDate: TimeInterval
  let seedRatioLimit: Double
  let seedRatioMode: SeedLimitMode
  let seedIdleLimit: Int
  let seedIdleMode: SeedLimitMode

  // Per-torrent bandwidth overrides, priority, and queue ordering
  let downloadLimit: Int
  let downloadLimited: Bool
  let uploadLimit: Int
  let uploadLimited: Bool
  let honorsSessionLimits: Bool
  let bandwidthPriority: TorrentBandwidthPriority
  let queuePosition: Int

  // Precomputed normalized tracker hosts (excluded from CodingKeys)
  let allTrackerHosts: [String]
  let primaryTrackerHost: String?

  enum CodingKeys: String, CodingKey {
    case id, name, status, percentDone, totalSize, leftUntilDone
    case rateDownload, rateUpload, uploadRatio, uploadedEver, downloadedEver
    case eta, error, errorString, downloadDir, addedDate
    case trackerStats, files, fileStats, labels
    case hashString, isPrivate, sizeWhenDone, recheckProgress
    case peersConnected, peersSendingToUs, peersGettingFromUs, peers
    case pieces, pieceCount, pieceSize
    case secondsSeeding, secondsDownloading, doneDate, activityDate
    case seedRatioLimit, seedRatioMode, seedIdleLimit, seedIdleMode
    case downloadLimit, downloadLimited, uploadLimit, uploadLimited
    case honorsSessionLimits, bandwidthPriority, queuePosition
  }

  init(
    id: Int,
    name: String,
    status: TorrentStatus,
    percentDone: Double,
    totalSize: Int64,
    leftUntilDone: Int64,
    rateDownload: Int64,
    rateUpload: Int64,
    uploadRatio: Double,
    uploadedEver: Int64,
    downloadedEver: Int64,
    eta: Int64,
    error: Int,
    errorString: String,
    downloadDir: String,
    addedDate: TimeInterval,
    trackerStats: [TrackerStat] = [],
    files: [TorrentFile] = [],
    fileStats: [TorrentFileStat] = [],
    labels: [String] = [],
    hashString: String = "",
    isPrivate: Bool = false,
    sizeWhenDone: Int64 = 0,
    recheckProgress: Double = 0,
    peersConnected: Int = 0,
    peersSendingToUs: Int = 0,
    peersGettingFromUs: Int = 0,
    peers: [TorrentPeer] = [],
    pieces: String? = nil,
    pieceCount: Int = 0,
    pieceSize: Int64 = 0,
    secondsSeeding: Int64 = 0,
    secondsDownloading: Int64 = 0,
    doneDate: TimeInterval = 0,
    activityDate: TimeInterval = 0,
    seedRatioLimit: Double = 2.0,
    seedRatioMode: SeedLimitMode = .global,
    seedIdleLimit: Int = 30,
    seedIdleMode: SeedLimitMode = .global,
    downloadLimit: Int = 0,
    downloadLimited: Bool = false,
    uploadLimit: Int = 0,
    uploadLimited: Bool = false,
    honorsSessionLimits: Bool = true,
    bandwidthPriority: TorrentBandwidthPriority = .normal,
    queuePosition: Int = 0
  ) {
    self.id = id
    self.name = name
    self.status = status
    self.percentDone = percentDone
    self.totalSize = totalSize
    self.leftUntilDone = leftUntilDone
    self.rateDownload = rateDownload
    self.rateUpload = rateUpload
    self.uploadRatio = uploadRatio
    self.uploadedEver = uploadedEver
    self.downloadedEver = downloadedEver
    self.eta = eta
    self.error = error
    self.errorString = errorString
    self.downloadDir = downloadDir
    self.addedDate = addedDate
    self.trackerStats = trackerStats
    self.files = files
    self.fileStats = fileStats
    self.labels = TorrentLabelUtility.normalizeList(labels)
    self.hashString = hashString
    self.isPrivate = isPrivate
    self.sizeWhenDone = sizeWhenDone
    self.recheckProgress = recheckProgress
    self.peersConnected = peersConnected
    self.peersSendingToUs = peersSendingToUs
    self.peersGettingFromUs = peersGettingFromUs
    self.peers = peers
    self.pieces = pieces
    self.pieceCount = max(0, pieceCount)
    self.pieceSize = max(0, pieceSize)
    self.secondsSeeding = secondsSeeding
    self.secondsDownloading = secondsDownloading
    self.doneDate = doneDate
    self.activityDate = activityDate
    self.seedRatioLimit = seedRatioLimit
    self.seedRatioMode = seedRatioMode
    self.seedIdleLimit = seedIdleLimit
    self.seedIdleMode = seedIdleMode
    self.downloadLimit = max(0, downloadLimit)
    self.downloadLimited = downloadLimited
    self.uploadLimit = max(0, uploadLimit)
    self.uploadLimited = uploadLimited
    self.honorsSessionLimits = honorsSessionLimits
    self.bandwidthPriority = bandwidthPriority
    self.queuePosition = max(0, queuePosition)
    let extractedHosts = Self.extractTrackerHosts(from: trackerStats)
    self.allTrackerHosts = extractedHosts
    self.primaryTrackerHost = extractedHosts.first
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(Int.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Untitled Torrent"
    status = try c.decodeIfPresent(TorrentStatus.self, forKey: .status) ?? .stopped
    percentDone = try c.decodeIfPresent(Double.self, forKey: .percentDone) ?? 0
    totalSize = try c.decodeIfPresent(Int64.self, forKey: .totalSize) ?? 0
    leftUntilDone = try c.decodeIfPresent(Int64.self, forKey: .leftUntilDone) ?? 0
    rateDownload = try c.decodeIfPresent(Int64.self, forKey: .rateDownload) ?? 0
    rateUpload = try c.decodeIfPresent(Int64.self, forKey: .rateUpload) ?? 0
    uploadRatio = try c.decodeIfPresent(Double.self, forKey: .uploadRatio) ?? 0
    uploadedEver = try c.decodeIfPresent(Int64.self, forKey: .uploadedEver) ?? 0
    downloadedEver = try c.decodeIfPresent(Int64.self, forKey: .downloadedEver) ?? 0
    eta = try c.decodeIfPresent(Int64.self, forKey: .eta) ?? -1
    error = try c.decodeIfPresent(Int.self, forKey: .error) ?? 0
    errorString = try c.decodeIfPresent(String.self, forKey: .errorString) ?? ""
    downloadDir = try c.decodeIfPresent(String.self, forKey: .downloadDir) ?? ""
    addedDate = try c.decodeIfPresent(TimeInterval.self, forKey: .addedDate) ?? 0
    trackerStats = try c.decodeIfPresent([TrackerStat].self, forKey: .trackerStats) ?? []
    files = try c.decodeIfPresent([TorrentFile].self, forKey: .files) ?? []
    fileStats = try c.decodeIfPresent([TorrentFileStat].self, forKey: .fileStats) ?? []
    let rawLabels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
    labels = TorrentLabelUtility.normalizeList(rawLabels)
    hashString = try c.decodeIfPresent(String.self, forKey: .hashString) ?? ""
    isPrivate = try c.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
    sizeWhenDone = try c.decodeIfPresent(Int64.self, forKey: .sizeWhenDone) ?? 0
    recheckProgress = try c.decodeIfPresent(Double.self, forKey: .recheckProgress) ?? 0
    peersConnected = try c.decodeIfPresent(Int.self, forKey: .peersConnected) ?? 0
    peersSendingToUs = try c.decodeIfPresent(Int.self, forKey: .peersSendingToUs) ?? 0
    peersGettingFromUs = try c.decodeIfPresent(Int.self, forKey: .peersGettingFromUs) ?? 0
    peers = try c.decodeIfPresent([TorrentPeer].self, forKey: .peers) ?? []
    pieces = try c.decodeIfPresent(String.self, forKey: .pieces)
    pieceCount = max(0, try c.decodeIfPresent(Int.self, forKey: .pieceCount) ?? 0)
    pieceSize = max(0, try c.decodeIfPresent(Int64.self, forKey: .pieceSize) ?? 0)
    secondsSeeding = try c.decodeIfPresent(Int64.self, forKey: .secondsSeeding) ?? 0
    secondsDownloading = try c.decodeIfPresent(Int64.self, forKey: .secondsDownloading) ?? 0
    doneDate = try c.decodeIfPresent(TimeInterval.self, forKey: .doneDate) ?? 0
    activityDate = try c.decodeIfPresent(TimeInterval.self, forKey: .activityDate) ?? 0
    seedRatioLimit = try c.decodeIfPresent(Double.self, forKey: .seedRatioLimit) ?? 2.0
    seedRatioMode = try c.decodeIfPresent(SeedLimitMode.self, forKey: .seedRatioMode) ?? .global
    seedIdleLimit = try c.decodeIfPresent(Int.self, forKey: .seedIdleLimit) ?? 30
    seedIdleMode = try c.decodeIfPresent(SeedLimitMode.self, forKey: .seedIdleMode) ?? .global
    downloadLimit = max(0, try c.decodeIfPresent(Int.self, forKey: .downloadLimit) ?? 0)
    downloadLimited = try c.decodeIfPresent(Bool.self, forKey: .downloadLimited) ?? false
    uploadLimit = max(0, try c.decodeIfPresent(Int.self, forKey: .uploadLimit) ?? 0)
    uploadLimited = try c.decodeIfPresent(Bool.self, forKey: .uploadLimited) ?? false
    honorsSessionLimits = try c.decodeIfPresent(Bool.self, forKey: .honorsSessionLimits) ?? true
    bandwidthPriority =
      try c.decodeIfPresent(TorrentBandwidthPriority.self, forKey: .bandwidthPriority) ?? .normal
    queuePosition = max(0, try c.decodeIfPresent(Int.self, forKey: .queuePosition) ?? 0)
    let extractedHosts = Self.extractTrackerHosts(from: trackerStats)
    allTrackerHosts = extractedHosts
    primaryTrackerHost = extractedHosts.first
  }

  var trimmedErrorString: String {
    errorString.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var stableIdentityKey: String {
    let normalizedHash = hashString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !normalizedHash.isEmpty {
      return "hash:\(normalizedHash)"
    }
    return "id:\(id)"
  }

  var hasError: Bool {
    error != 0 || !trimmedErrorString.isEmpty
  }

  var hasTrackerAnnounceError: Bool {
    if error == 1 || error == 2 {
      return true
    }
    if error == 0 && !trimmedErrorString.isEmpty {
      return true
    }
    return trackerStats.contains { $0.hasAnnounced && !$0.lastAnnounceSucceeded }
  }

  var errorCategoryLabel: String {
    switch error {
    case 1: return L10n.string("Tracker Warning")
    case 2: return L10n.string("Tracker Error")
    case 3: return L10n.string("Local Error")
    default: return L10n.string("Tracker Error")
    }
  }

  var displayErrorMessage: String? {
    if !trimmedErrorString.isEmpty {
      return SensitiveTextRedactor.redactSensitiveText(trimmedErrorString)
    }
    if error != 0 {
      if let failingTracker = trackerStats.first(where: {
        !$0.lastAnnounceSucceeded && !$0.redactedLastAnnounceResult.isEmpty
      }) {
        return failingTracker.redactedLastAnnounceResult
      }
      return L10n.format("%@ (code %lld)", errorCategoryLabel, error)
    }
    return nil
  }

  var isActive: Bool {
    rateDownload > 0 || rateUpload > 0
  }

  var completedBytes: Int64 {
    let target = sizeWhenDone > 0 ? sizeWhenDone : totalSize
    if target > 0 {
      return max(0, target - leftUntilDone)
    }
    return downloadedEver
  }

  var effectiveTotalBytes: Int64 {
    sizeWhenDone > 0 ? sizeWhenDone : totalSize
  }

  var displayedProgress: Double {
    if status == .check {
      return min(max(recheckProgress, 0), 1)
    }
    return min(max(percentDone, 0), 1)
  }

  func hasLabel(_ label: String) -> Bool {
    let target = label.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return false }
    return labels.contains { $0.caseInsensitiveCompare(target) == .orderedSame }
  }

  private static func extractTrackerHosts(from trackerStats: [TrackerStat]) -> [String] {
    var seen = Set<String>()
    var hosts: [String] = []
    for stat in trackerStats {
      let fromAnnounce = TrackerHitAndRunOverride.normalizeHost(stat.announce)
      let candidate =
        !fromAnnounce.isEmpty ? fromAnnounce : TrackerHitAndRunOverride.normalizeHost(stat.host)
      if !candidate.isEmpty, seen.insert(candidate).inserted {
        hosts.append(candidate)
      }
    }
    return hosts
  }

  var isCompleted: Bool {
    guard leftUntilDone == 0 else { return false }
    if doneDate > 0 || status.isSeedingGroup {
      return true
    }
    return percentDone >= 0.9999 && effectiveTotalBytes > 0
  }

  func effectiveSeedRatioTarget(session: SessionConfig?) -> Double? {
    switch seedRatioMode {
    case .unlimited:
      return nil
    case .single:
      return seedRatioLimit >= 0 ? seedRatioLimit : nil
    case .global:
      guard let session, session.seedRatioLimited, session.seedRatioLimit >= 0 else {
        return nil
      }
      return session.seedRatioLimit
    }
  }

  func effectiveSeedIdleMinutes(session: SessionConfig?) -> Int? {
    switch seedIdleMode {
    case .unlimited:
      return nil
    case .single:
      return seedIdleLimit > 0 ? seedIdleLimit : nil
    case .global:
      guard let session, session.idleSeedingLimitEnabled, session.idleSeedingLimit > 0 else {
        return nil
      }
      return session.idleSeedingLimit
    }
  }

  func withPeers(_ newPeers: [TorrentPeer]) -> Torrent {
    withInspectorDetails(files: files, fileStats: fileStats, peers: newPeers)
  }

  func withInspectorDetails(
    files newFiles: [TorrentFile],
    fileStats newFileStats: [TorrentFileStat],
    peers newPeers: [TorrentPeer]
  ) -> Torrent {
    Torrent(
      id: id,
      name: name,
      status: status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: eta,
      error: error,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: trackerStats,
      files: newFiles,
      fileStats: newFileStats,
      labels: labels,
      hashString: hashString,
      isPrivate: isPrivate,
      sizeWhenDone: sizeWhenDone,
      recheckProgress: recheckProgress,
      peersConnected: peersConnected,
      peersSendingToUs: peersSendingToUs,
      peersGettingFromUs: peersGettingFromUs,
      peers: newPeers,
      pieces: pieces,
      pieceCount: pieceCount,
      pieceSize: pieceSize,
      secondsSeeding: secondsSeeding,
      secondsDownloading: secondsDownloading,
      doneDate: doneDate,
      activityDate: activityDate,
      seedRatioLimit: seedRatioLimit,
      seedRatioMode: seedRatioMode,
      seedIdleLimit: seedIdleLimit,
      seedIdleMode: seedIdleMode,
      downloadLimit: downloadLimit,
      downloadLimited: downloadLimited,
      uploadLimit: uploadLimit,
      uploadLimited: uploadLimited,
      honorsSessionLimits: honorsSessionLimits,
      bandwidthPriority: bandwidthPriority,
      queuePosition: queuePosition
    )
  }

  var pieceMap: TorrentPieceMap? {
    guard let pieces else { return nil }
    return TorrentPieceMap(
      torrentID: id,
      piecesBase64: pieces,
      pieceCount: pieceCount,
      pieceSize: pieceSize
    )
  }

  var hasCustomSpeedLimit: Bool {
    downloadLimited || uploadLimited
  }

  var fileEntries: [TorrentFileEntry] {
    files.enumerated().map { index, file in
      let stat =
        index < fileStats.count
        ? fileStats[index] : TorrentFileStat(bytesCompleted: file.bytesCompleted)
      return TorrentFileEntry(
        id: index,
        name: file.name,
        length: file.length,
        bytesCompleted: max(file.bytesCompleted, stat.bytesCompleted),
        wanted: stat.wanted,
        priority: stat.priority
      )
    }
  }

  func updatingOptimisticFields(
    status: TorrentStatus? = nil,
    rateDownload: Int64? = nil,
    rateUpload: Int64? = nil,
    eta: Int64? = nil,
    fileStats: [TorrentFileStat]? = nil,
    downloadLimited: Bool? = nil,
    downloadLimit: Int? = nil,
    uploadLimited: Bool? = nil,
    uploadLimit: Int? = nil,
    honorsSessionLimits: Bool? = nil,
    bandwidthPriority: TorrentBandwidthPriority? = nil,
    queuePosition: Int? = nil
  ) -> Torrent {
    Torrent(
      id: id,
      name: name,
      status: status ?? self.status,
      percentDone: percentDone,
      totalSize: totalSize,
      leftUntilDone: leftUntilDone,
      rateDownload: rateDownload ?? self.rateDownload,
      rateUpload: rateUpload ?? self.rateUpload,
      uploadRatio: uploadRatio,
      uploadedEver: uploadedEver,
      downloadedEver: downloadedEver,
      eta: eta ?? self.eta,
      error: error,
      errorString: errorString,
      downloadDir: downloadDir,
      addedDate: addedDate,
      trackerStats: trackerStats,
      files: files,
      fileStats: fileStats ?? self.fileStats,
      labels: labels,
      hashString: hashString,
      isPrivate: isPrivate,
      sizeWhenDone: sizeWhenDone,
      recheckProgress: recheckProgress,
      peersConnected: peersConnected,
      peersSendingToUs: peersSendingToUs,
      peersGettingFromUs: peersGettingFromUs,
      peers: peers,
      pieces: pieces,
      pieceCount: pieceCount,
      pieceSize: pieceSize,
      secondsSeeding: secondsSeeding,
      secondsDownloading: secondsDownloading,
      doneDate: doneDate,
      activityDate: activityDate,
      seedRatioLimit: seedRatioLimit,
      seedRatioMode: seedRatioMode,
      seedIdleLimit: seedIdleLimit,
      seedIdleMode: seedIdleMode,
      downloadLimit: downloadLimit ?? self.downloadLimit,
      downloadLimited: downloadLimited ?? self.downloadLimited,
      uploadLimit: uploadLimit ?? self.uploadLimit,
      uploadLimited: uploadLimited ?? self.uploadLimited,
      honorsSessionLimits: honorsSessionLimits ?? self.honorsSessionLimits,
      bandwidthPriority: bandwidthPriority ?? self.bandwidthPriority,
      queuePosition: queuePosition ?? self.queuePosition
    )
  }
}
