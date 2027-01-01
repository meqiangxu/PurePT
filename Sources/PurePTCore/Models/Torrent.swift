import Foundation

/// Transmission torrent lifecycle status.
public enum TorrentStatus: Int, Codable, Hashable, Sendable {
  /// Torrent is paused.
  case stopped = 0
  /// Torrent is queued for local data verification.
  case checkWait = 1
  /// Torrent is verifying local data.
  case check = 2
  /// Torrent is queued to download.
  case downloadWait = 3
  /// Torrent is actively downloading.
  case download = 4
  /// Torrent is queued to seed.
  case seedWait = 5
  /// Torrent is actively seeding.
  case seed = 6

  /// Decodes a status integer, defaulting unknown codes to `.stopped`.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = TorrentStatus(rawValue: raw) ?? .stopped
  }

  /// Localized human-readable label for this status.
  public var label: String {
    label(locale: L10n.currentLocale)
  }

  /// Localized human-readable label for this status in the specified locale.
  public func label(locale: String) -> String {
    switch self {
    case .stopped: return L10n.string("Paused", locale: locale)
    case .checkWait: return L10n.string("Queued to Verify", locale: locale)
    case .check: return L10n.string("Verifying", locale: locale)
    case .downloadWait: return L10n.string("Queued", locale: locale)
    case .download: return L10n.string("Downloading", locale: locale)
    case .seedWait: return L10n.string("Queued to Seed", locale: locale)
    case .seed: return L10n.string("Seeding", locale: locale)
    }
  }

  /// SF Symbol name representing this status.
  public var symbolName: String {
    switch self {
    case .stopped: return "pause.circle.fill"
    case .checkWait, .check: return "magnifyingglass.circle.fill"
    case .downloadWait, .download: return "arrow.down.circle.fill"
    case .seedWait, .seed: return "arrow.up.circle.fill"
    }
  }

  /// True when the torrent is stopped.
  public var isPaused: Bool { self == .stopped }
  /// True when the torrent is downloading or verifying.
  public var isDownloadingGroup: Bool {
    self == .download || self == .downloadWait || self == .check || self == .checkWait
  }
  /// True when the torrent is seeding or queued to seed.
  public var isSeedingGroup: Bool { self == .seed || self == .seedWait }
}

/// Per-torrent seeding ratio or idle stop limit mode.
public enum SeedLimitMode: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// Follow the global daemon session setting.
  case global = 0
  /// Use a per-torrent custom limit.
  case single = 1
  /// Seed indefinitely without a limit.
  case unlimited = 2

  /// Stable identifier matching the raw Transmission integer value.
  public var id: Int { rawValue }

  /// Decodes a seed limit mode, defaulting unknown codes to `.global`.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = SeedLimitMode(rawValue: raw) ?? .global
  }

  /// Localized display label for this limit mode.
  public var label: String {
    switch self {
    case .global: return L10n.string("Global")
    case .single: return L10n.string("Custom")
    case .unlimited: return L10n.string("Unlimited")
    }
  }
}

/// Relative bandwidth allocation priority for a torrent.
public enum TorrentBandwidthPriority: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// Low bandwidth priority (`-1`).
  case low = -1
  /// Normal bandwidth priority (`0`).
  case normal = 0
  /// High bandwidth priority (`1`).
  case high = 1

  /// Stable identifier matching the raw Transmission integer value.
  public var id: Int { rawValue }

  /// Decodes a bandwidth priority, defaulting unknown codes to `.normal`.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self = TorrentBandwidthPriority(rawValue: raw) ?? .normal
  }

  /// Localized display label for this priority.
  public var label: String {
    switch self {
    case .low: return L10n.string("Low")
    case .normal: return L10n.string("Normal")
    case .high: return L10n.string("High")
    }
  }

  /// SF Symbol name representing this priority.
  public var symbolName: String {
    switch self {
    case .low: return "arrow.down.circle"
    case .normal: return "equal.circle"
    case .high: return "arrow.up.circle"
    }
  }
}

/// Download priority for an individual file inside a torrent.
public enum TorrentFilePriority: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
  /// High priority (`1`).
  case high = 1
  /// Normal priority (`0`).
  case normal = 0
  /// Low priority (`-1`).
  case low = -1

  /// Stable identifier matching the raw Transmission integer value.
  public var id: Int { rawValue }

  /// Normalizes an arbitrary integer priority into `.low`, `.normal`, or `.high`.
  public init(rawPriority: Int) {
    if rawPriority > 0 {
      self = .high
    } else if rawPriority < 0 {
      self = .low
    } else {
      self = .normal
    }
  }

  /// Decodes a file priority from a raw integer value.
  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let raw = try container.decode(Int.self)
    self.init(rawPriority: raw)
  }

  /// Localized display label for this file priority.
  public var label: String {
    switch self {
    case .high: return L10n.string("High")
    case .normal: return L10n.string("Normal")
    case .low: return L10n.string("Low")
    }
  }

  /// SF Symbol name representing this file priority.
  public var symbolName: String {
    switch self {
    case .high: return "arrow.up.circle"
    case .normal: return "equal.circle"
    case .low: return "arrow.down.circle"
    }
  }
}

/// Queue reordering operations supported by Transmission RPC.
public enum TorrentQueueAction: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Move selected torrents to the front of the queue.
  case moveToTop = "queue-move-top"
  /// Move selected torrents up one slot in the queue.
  case moveUp = "queue-move-up"
  /// Move selected torrents down one slot in the queue.
  case moveDown = "queue-move-down"
  /// Move selected torrents to the end of the queue.
  case moveToBottom = "queue-move-bottom"

  /// RPC method name for this queue action.
  public var id: String { rawValue }

  /// Localized menu/button label for this queue action.
  public var label: String {
    switch self {
    case .moveToTop: return L10n.string("Move to Top")
    case .moveUp: return L10n.string("Move Up")
    case .moveDown: return L10n.string("Move Down")
    case .moveToBottom: return L10n.string("Move to Bottom")
    }
  }

  /// Compact localized label for toolbar controls.
  public var compactLabel: String {
    switch self {
    case .moveToTop: return L10n.string("Top")
    case .moveUp: return L10n.string("Up")
    case .moveDown: return L10n.string("Down")
    case .moveToBottom: return L10n.string("Bottom")
    }
  }

  /// SF Symbol name representing this queue movement.
  public var symbolName: String {
    switch self {
    case .moveToTop: return "arrow.up.to.line"
    case .moveUp: return "arrow.up"
    case .moveDown: return "arrow.down"
    case .moveToBottom: return "arrow.down.to.line"
    }
  }

  /// Localized phrase used in status notices after reordering.
  public var noticePhrase: String {
    switch self {
    case .moveToTop: return L10n.string("to top of queue")
    case .moveUp: return L10n.string("up in queue")
    case .moveDown: return L10n.string("down in queue")
    case .moveToBottom: return L10n.string("to bottom of queue")
    }
  }
}

/// Computes optimistic queue position assignments after a `TorrentQueueAction`.
public enum TorrentQueueOrderPlanner {
  /// Returns updated 0-based queue positions keyed by `TorrentID` for the given action.
  public static func reorderedQueuePositions(
    torrents: [Torrent],
    targetIDs: Set<TorrentID>,
    action: TorrentQueueAction
  ) -> [TorrentID: Int] {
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

    var positions: [TorrentID: Int] = [:]
    positions.reserveCapacity(orderedIDs.count)
    for (index, id) in orderedIDs.enumerated() {
      positions[id] = index
    }
    return positions
  }
}

/// Per-tracker announce and scrape statistics reported by the daemon.
public struct TrackerStat: Codable, Identifiable, Hashable, Sendable {
  /// Backend-assigned tracker index within the torrent.
  public let id: Int
  /// Raw announce URL (may contain a passkey; never surface unredacted).
  public let announce: String
  /// Raw scrape URL.
  public let scrape: String
  /// Tracker host string reported by the daemon.
  public let host: String
  /// Tracker tier index.
  public let tier: Int
  /// Whether the most recent announce succeeded.
  public let lastAnnounceSucceeded: Bool
  /// Raw tracker message from the most recent announce.
  public let lastAnnounceResult: String
  /// Unix timestamp of the most recent announce.
  public let lastAnnounceTime: TimeInterval
  /// Peer count returned by the most recent announce.
  public let lastAnnouncePeerCount: Int
  /// Unix timestamp scheduled for the next announce.
  public let nextAnnounceTime: TimeInterval
  /// Number of seeders reported by scrape (`-1` if unknown).
  public let seederCount: Int
  /// Number of leechers reported by scrape (`-1` if unknown).
  public let leecherCount: Int
  /// Number of completed downloads reported by scrape (`-1` if unknown).
  public let downloadCount: Int
  /// Whether this tracker has been announced to at least once.
  public let hasAnnounced: Bool
  /// Transmission announce state code.
  public let announceState: Int

  enum CodingKeys: String, CodingKey {
    case id, announce, scrape, host, tier
    case lastAnnounceSucceeded, lastAnnounceResult, lastAnnounceTime, lastAnnouncePeerCount
    case nextAnnounceTime, seederCount, leecherCount, downloadCount, hasAnnounced, announceState
  }

  /// Creates a tracker statistics record.
  public init(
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

  /// Decodes a tracker statistics record with resilient defaults for missing fields.
  public init(from decoder: Decoder) throws {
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

  /// Normalized display host without passkeys or credentials.
  public var displayHost: String {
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

  /// Passkey-redacted announce URL safe for display and diagnostics.
  public var redactedAnnounceURL: String {
    SensitiveTextRedactor.redactTrackerURL(announce)
  }

  /// Passkey-redacted message from the most recent announce attempt.
  public var redactedLastAnnounceResult: String {
    let trimmed = lastAnnounceResult.trimmingCharacters(in: .whitespacesAndNewlines)
    return SensitiveTextRedactor.redactSensitiveText(trimmed)
  }

  /// Localized label describing `announceState`.
  public var announceStateLabel: String {
    switch announceState {
    case 0: return L10n.string("Inactive")
    case 1: return L10n.string("Waiting")
    case 2: return L10n.string("Queued")
    case 3: return L10n.string("Active")
    default: return L10n.string("Unknown")
    }
  }
}

/// Static file metadata inside a torrent.
public struct TorrentFile: Codable, Hashable, Sendable {
  /// Relative file path inside the torrent root.
  public let name: String
  /// Total file length in bytes.
  public let length: Int64
  /// Completed byte count for this file.
  public let bytesCompleted: Int64

  enum CodingKeys: String, CodingKey {
    case name, length, bytesCompleted
  }

  /// Creates a torrent file entry with non-negative byte counts.
  public init(name: String, length: Int64, bytesCompleted: Int64) {
    self.name = name
    self.length = max(0, length)
    self.bytesCompleted = max(0, bytesCompleted)
  }

  /// Decodes a torrent file entry with safe defaults.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    length = max(0, try c.decodeIfPresent(Int64.self, forKey: .length) ?? 0)
    bytesCompleted = max(0, try c.decodeIfPresent(Int64.self, forKey: .bytesCompleted) ?? 0)
  }
}

/// Dynamic per-file selection and priority state inside a torrent.
public struct TorrentFileStat: Codable, Hashable, Sendable {
  /// Completed byte count reported in `fileStats`.
  public let bytesCompleted: Int64
  /// Whether the file is selected for download.
  public let wanted: Bool
  /// Raw integer priority (`-1`, `0`, or `1`).
  public let priority: Int

  enum CodingKeys: String, CodingKey {
    case bytesCompleted, wanted, priority
  }

  /// Creates a file stat record.
  public init(bytesCompleted: Int64 = 0, wanted: Bool = true, priority: Int = 0) {
    self.bytesCompleted = max(0, bytesCompleted)
    self.wanted = wanted
    self.priority = priority
  }

  /// Decodes a file stat record with safe defaults.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    bytesCompleted = max(0, try c.decodeIfPresent(Int64.self, forKey: .bytesCompleted) ?? 0)
    wanted = try c.decodeIfPresent(Bool.self, forKey: .wanted) ?? true
    priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
  }

  /// Returns a copy with updated `wanted` or `priority` values for optimistic UI updates.
  public func updating(wanted: Bool? = nil, priority: Int? = nil) -> TorrentFileStat {
    TorrentFileStat(
      bytesCompleted: bytesCompleted,
      wanted: wanted ?? self.wanted,
      priority: priority ?? self.priority
    )
  }
}

/// Combined file metadata and dynamic selection state for UI/file-tree presentation.
public struct TorrentFileEntry: Identifiable, Hashable, Sendable {
  /// Zero-based file index within the torrent.
  public let id: Int
  /// Relative file path inside the torrent root.
  public let name: String
  /// Total byte length of the file.
  public let length: Int64
  /// Completed bytes downloaded so far.
  public let bytesCompleted: Int64
  /// Whether the file is wanted.
  public let wanted: Bool
  /// Raw integer file priority.
  public let priority: Int

  /// Creates a combined torrent file entry.
  public init(
    id: Int,
    name: String,
    length: Int64,
    bytesCompleted: Int64,
    wanted: Bool,
    priority: Int
  ) {
    self.id = id
    self.name = name
    self.length = length
    self.bytesCompleted = bytesCompleted
    self.wanted = wanted
    self.priority = priority
  }

  /// Typed file priority derived from `priority`.
  public var filePriority: TorrentFilePriority {
    TorrentFilePriority(rawPriority: priority)
  }

  /// Clamped completion ratio in `0...1`.
  public var progress: Double {
    guard length > 0 else { return 1.0 }
    return min(max(Double(bytesCompleted) / Double(length), 0), 1)
  }

  /// True when all bytes of the file are downloaded.
  public var isCompleted: Bool {
    length >= 0 && bytesCompleted >= length
  }
}

/// Connected peer telemetry reported for a torrent.
public struct TorrentPeer: Codable, Identifiable, Hashable, Sendable {
  /// Peer IP address.
  public let address: String
  /// Peer port number.
  public let port: Int
  /// Reported peer client name.
  public let clientName: String
  /// Peer completion progress in `0...1`.
  public let progress: Double
  /// Download rate from this peer in bytes/sec.
  public let rateToClient: Int64
  /// Upload rate to this peer in bytes/sec.
  public let rateToPeer: Int64
  /// Peer status flag string.
  public let flagStr: String
  /// Whether the peer connection is encrypted.
  public let isEncrypted: Bool
  /// Whether the peer connection uses uTP.
  public let isUTP: Bool

  /// Host and port formatted cleanly for IPv4 or IPv6 addresses.
  public var formattedEndpoint: String {
    if address.contains(":"), !address.hasPrefix("[") {
      return "[\(address)]:\(port)"
    }
    return "\(address):\(port)"
  }

  /// Stable identifier combining peer endpoint and transport protocol.
  public var id: String { "\(formattedEndpoint)-\(isUTP ? "utp" : "tcp")" }

  enum CodingKeys: String, CodingKey {
    case address, port, clientName, progress, rateToClient, rateToPeer, flagStr, isEncrypted, isUTP
  }

  /// Creates a torrent peer telemetry record.
  public init(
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
    self.port = max(0, port)
    self.clientName = clientName
    self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
    self.rateToClient = max(0, rateToClient)
    self.rateToPeer = max(0, rateToPeer)
    self.flagStr = flagStr
    self.isEncrypted = isEncrypted
    self.isUTP = isUTP
  }

  /// Decodes a torrent peer record with safe clamping for missing or non-finite values.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    address = try c.decodeIfPresent(String.self, forKey: .address) ?? ""
    port = max(0, try c.decodeIfPresent(Int.self, forKey: .port) ?? 0)
    clientName = try c.decodeIfPresent(String.self, forKey: .clientName) ?? "Unknown"
    let rawProgress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
    progress = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
    rateToClient = max(0, try c.decodeIfPresent(Int64.self, forKey: .rateToClient) ?? 0)
    rateToPeer = max(0, try c.decodeIfPresent(Int64.self, forKey: .rateToPeer) ?? 0)
    flagStr = try c.decodeIfPresent(String.self, forKey: .flagStr) ?? ""
    isEncrypted = try c.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
    isUTP = try c.decodeIfPresent(Bool.self, forKey: .isUTP) ?? false
  }
}

/// Complete domain representation of a torrent tracked by PurePT.
public struct Torrent: Codable, Identifiable, Hashable, Sendable {
  /// Canonical hash-based torrent identifier (or synthetic Transmission fallback when omitted).
  public let id: TorrentID
  /// Backend-local Transmission numeric torrent ID when known.
  public let transmissionID: Int?
  /// Display name of the torrent.
  public let name: String
  /// Current lifecycle status.
  public let status: TorrentStatus
  // Keep the defaults used by existing clients while preserving wire availability.
  struct TelemetryAvailability: Hashable, Sendable {
    var name = true
    var status = true
    var progress = true
    var recheck = true
    var download = true
    var upload = true
    var ratio = true
    var seedingTime = true
    var trackerStats = true
    var downloadDir = true
    var addedDate = true
    var uploadedEver = true
    var peersConnected = true
    var completion = true
    var category = true
    var labels = true
  }

  var telemetry = TelemetryAvailability()

  /// Clamped completion fraction in `0...1`.
  public let percentDone: Double
  /// Total size of all files in bytes.
  public let totalSize: Int64
  /// Remaining bytes to download.
  public let leftUntilDone: Int64
  /// Current download speed in bytes/sec.
  public let rateDownload: Int64
  /// Current upload speed in bytes/sec.
  public let rateUpload: Int64
  /// Lifetime share ratio reported by the daemon.
  public let uploadRatio: Double
  /// Lifetime uploaded bytes.
  public let uploadedEver: Int64
  /// Lifetime downloaded bytes.
  public let downloadedEver: Int64
  /// Estimated seconds remaining (`-1` when unavailable).
  public let eta: Int64
  /// Transmission error category code (`0` when healthy).
  public let error: Int
  /// Raw error string reported by the daemon.
  public let errorString: String
  /// Download directory path on the daemon host.
  public let downloadDir: String
  /// Unix timestamp when the torrent was added.
  public let addedDate: TimeInterval
  /// Tracker announce/scrape status entries.
  public let trackerStats: [TrackerStat]
  /// Static file list (populated when requested).
  public let files: [TorrentFile]
  /// Per-file wanted/priority state (populated when requested).
  public let fileStats: [TorrentFileStat]
  /// Normalized deduplicated torrent labels.
  public let labels: [String]
  /// Optional daemon category name (e.g., qBittorrent category, distinct from tags/labels).
  public let category: String?
  /// Optional automatic torrent management flag reported by daemons that support categories.
  public let autoManaged: Bool?

  /// Original infohash string reported by the backend.
  public let hashString: String
  /// Whether the torrent has the BitTorrent private flag set.
  public let isPrivate: Bool
  /// Whether torrent privacy could not be determined (e.g. qBittorrent 4.x with PT Safe Mode).
  public let isPrivateUnknown: Bool
  /// Total bytes selected for download.
  public let sizeWhenDone: Int64
  /// Clamped local verification progress in `0...1`.
  public let recheckProgress: Double
  /// Number of connected peers.
  public let peersConnected: Int
  /// Number of peers currently sending data to us.
  public let peersSendingToUs: Int
  /// Number of peers currently receiving data from us.
  public let peersGettingFromUs: Int
  /// Detailed peer telemetry list (populated when requested).
  public let peers: [TorrentPeer]
  /// Base64-encoded piece availability bitfield.
  public let pieces: String?
  /// Total number of pieces in the torrent.
  public let pieceCount: Int
  /// Byte size of each piece.
  public let pieceSize: Int64

  /// Cumulative seeding duration in seconds.
  public let secondsSeeding: Int64
  /// Cumulative downloading duration in seconds.
  public let secondsDownloading: Int64
  /// Unix timestamp when download completed (`0` if incomplete).
  public let doneDate: TimeInterval
  /// Unix timestamp of the most recent transfer activity.
  public let activityDate: TimeInterval
  /// Per-torrent share ratio stop target.
  public let seedRatioLimit: Double
  /// Per-torrent share ratio limit mode.
  public let seedRatioMode: SeedLimitMode
  /// Per-torrent idle seeding stop timeout in minutes.
  public let seedIdleLimit: Int
  /// Per-torrent idle seeding limit mode.
  public let seedIdleMode: SeedLimitMode

  /// Per-torrent download cap in KB/s.
  public let downloadLimit: Int
  /// Whether `downloadLimit` is enforced.
  public let downloadLimited: Bool
  /// Per-torrent upload cap in KB/s.
  public let uploadLimit: Int
  /// Whether `uploadLimit` is enforced.
  public let uploadLimited: Bool
  /// Whether global daemon speed limits apply to this torrent.
  public let honorsSessionLimits: Bool
  /// Relative bandwidth priority.
  public let bandwidthPriority: TorrentBandwidthPriority
  /// Zero-based queue position.
  public let queuePosition: Int

  /// Precomputed deduplicated tracker hosts ordered by tier.
  public let allTrackerHosts: [String]
  /// Primary tracker host derived from `allTrackerHosts`.
  public let primaryTrackerHost: String?

  enum CodingKeys: String, CodingKey {
    case id, transmissionID, name, status, percentDone, totalSize, leftUntilDone
    case rateDownload, rateUpload, uploadRatio, uploadedEver, downloadedEver
    case eta, error, errorString, downloadDir, addedDate
    case trackerStats, files, fileStats, labels, category, autoManaged
    case hashString, isPrivate, isPrivateUnknown, sizeWhenDone, recheckProgress
    case peersConnected, peersSendingToUs, peersGettingFromUs, peers
    case pieces, pieceCount, pieceSize
    case secondsSeeding, secondsDownloading, doneDate, activityDate
    case seedRatioLimit, seedRatioMode, seedIdleLimit, seedIdleMode
    case downloadLimit, downloadLimited, uploadLimit, uploadLimited
    case honorsSessionLimits, bandwidthPriority, queuePosition
  }

  /// Creates a `Torrent` model value with normalized bounds and precomputed tracker hosts.
  public init(
    id: TorrentID,
    transmissionID: Int? = nil,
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
    category: String? = nil,
    autoManaged: Bool? = nil,
    hashString: String? = nil,
    isPrivate: Bool = false,
    isPrivateUnknown: Bool = false,
    sizeWhenDone: Int64? = nil,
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
    self.transmissionID = transmissionID ?? id.fallbackTransmissionID
    self.name = name
    self.status = status
    self.percentDone = percentDone.isFinite ? min(max(percentDone, 0), 1) : 0
    let clampedTotalSize = max(0, totalSize)
    self.totalSize = clampedTotalSize
    self.leftUntilDone = max(0, leftUntilDone)
    self.rateDownload = max(0, rateDownload)
    self.rateUpload = max(0, rateUpload)
    self.uploadRatio = uploadRatio
    self.uploadedEver = max(0, uploadedEver)
    self.downloadedEver = max(0, downloadedEver)
    self.eta = eta
    self.error = error
    self.errorString = errorString
    self.downloadDir = downloadDir
    self.addedDate = addedDate.isFinite ? max(0, addedDate) : 0
    self.trackerStats = trackerStats
    self.files = files
    self.fileStats = fileStats
    self.labels = TorrentLabelUtility.normalizeList(labels)
    self.category = TorrentCategoryUtility.normalizeName(category)
    self.autoManaged = autoManaged
    self.hashString = hashString ?? (id.isFallbackTransmissionID ? "" : id.rawValue)
    self.isPrivate = isPrivate
    self.isPrivateUnknown = isPrivateUnknown
    self.sizeWhenDone = max(0, sizeWhenDone ?? clampedTotalSize)
    self.recheckProgress = recheckProgress.isFinite ? min(max(recheckProgress, 0), 1) : 0
    self.peersConnected = max(0, peersConnected)
    self.peersSendingToUs = max(0, peersSendingToUs)
    self.peersGettingFromUs = max(0, peersGettingFromUs)
    self.peers = peers
    self.pieces = pieces
    self.pieceCount = max(0, pieceCount)
    self.pieceSize = max(0, pieceSize)
    self.secondsSeeding = max(0, secondsSeeding)
    self.secondsDownloading = max(0, secondsDownloading)
    self.doneDate = doneDate.isFinite ? max(0, doneDate) : 0
    self.activityDate = activityDate.isFinite ? max(0, activityDate) : 0
    self.seedRatioLimit = seedRatioLimit
    self.seedRatioMode = seedRatioMode
    self.seedIdleLimit = max(0, seedIdleLimit)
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

  /// Decodes a `Torrent` from either Transmission JSON (integer `id`) or canonical PurePT JSON.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let decodedHashString = try c.decodeIfPresent(String.self, forKey: .hashString) ?? ""
    hashString = decodedHashString

    let explicitTransmissionID = try c.decodeIfPresent(Int.self, forKey: .transmissionID)
    let legacyNumericID = try? c.decodeIfPresent(Int.self, forKey: .id)
    let resolvedTransmissionID = explicitTransmissionID ?? legacyNumericID

    if let rawStringID = try? c.decode(String.self, forKey: .id),
      let canonicalFromID = TorrentID(validating: rawStringID)
    {
      id = canonicalFromID
      transmissionID = resolvedTransmissionID ?? canonicalFromID.fallbackTransmissionID
    } else if let canonicalFromHash = TorrentID(validating: decodedHashString) {
      id = canonicalFromHash
      transmissionID = resolvedTransmissionID
    } else if let txID = resolvedTransmissionID {
      id = .fallback(transmissionID: txID)
      transmissionID = txID
    } else {
      throw DecodingError.dataCorruptedError(
        forKey: .id,
        in: c,
        debugDescription: "Torrent requires either a non-empty hashString or numeric id."
      )
    }

    let wireName = try c.decodeIfPresent(String.self, forKey: .name)
    telemetry.name = wireName != nil
    name = wireName ?? "Untitled Torrent"
    let wireStatus = try c.decodeIfPresent(Int.self, forKey: .status).flatMap(
      TorrentStatus.init(rawValue:))
    telemetry.status = wireStatus != nil
    status = wireStatus ?? .stopped
    let wirePercentDone = try c.decodeIfPresent(Double.self, forKey: .percentDone)
    telemetry.progress = wirePercentDone.map(\.isFinite) ?? false
    let rawPercentDone = wirePercentDone ?? 0
    percentDone = rawPercentDone.isFinite ? min(max(rawPercentDone, 0), 1) : 0
    let decodedTotalSize = max(0, try c.decodeIfPresent(Int64.self, forKey: .totalSize) ?? 0)
    totalSize = decodedTotalSize
    let wireLeftUntilDone = try c.decodeIfPresent(Int64.self, forKey: .leftUntilDone)
    leftUntilDone = max(0, wireLeftUntilDone ?? 0)
    let wireRateDownload = try c.decodeIfPresent(Int64.self, forKey: .rateDownload)
    telemetry.download = wireRateDownload != nil
    rateDownload = max(0, wireRateDownload ?? 0)
    let wireRateUpload = try c.decodeIfPresent(Int64.self, forKey: .rateUpload)
    telemetry.upload = wireRateUpload != nil
    rateUpload = max(0, wireRateUpload ?? 0)
    let wireUploadRatio = try c.decodeIfPresent(Double.self, forKey: .uploadRatio)
    telemetry.ratio = wireUploadRatio != nil
    uploadRatio = wireUploadRatio ?? 0
    let wireUploadedEver = try c.decodeIfPresent(Int64.self, forKey: .uploadedEver)
    telemetry.uploadedEver = wireUploadedEver != nil
    uploadedEver = max(0, wireUploadedEver ?? 0)
    downloadedEver = max(0, try c.decodeIfPresent(Int64.self, forKey: .downloadedEver) ?? 0)
    eta = try c.decodeIfPresent(Int64.self, forKey: .eta) ?? -1
    error = try c.decodeIfPresent(Int.self, forKey: .error) ?? 0
    errorString = try c.decodeIfPresent(String.self, forKey: .errorString) ?? ""
    let wireDownloadDir = try c.decodeIfPresent(String.self, forKey: .downloadDir)
    telemetry.downloadDir = wireDownloadDir != nil
    downloadDir = wireDownloadDir ?? ""
    let wireAddedDate = try c.decodeIfPresent(TimeInterval.self, forKey: .addedDate)
    telemetry.addedDate = wireAddedDate.map(\.isFinite) ?? false
    let rawAddedDate = wireAddedDate ?? 0
    addedDate = rawAddedDate.isFinite ? max(0, rawAddedDate) : 0
    let wireTrackers = try c.decodeIfPresent([TrackerStat].self, forKey: .trackerStats)
    telemetry.trackerStats = wireTrackers != nil
    trackerStats = wireTrackers ?? []
    files = try c.decodeIfPresent([TorrentFile].self, forKey: .files) ?? []
    fileStats = try c.decodeIfPresent([TorrentFileStat].self, forKey: .fileStats) ?? []
    let rawLabels = try c.decodeIfPresent([String].self, forKey: .labels)
    telemetry.labels = rawLabels != nil
    labels = TorrentLabelUtility.normalizeList(rawLabels ?? [])
    let wireCategory = try c.decodeIfPresent(String.self, forKey: .category)
    telemetry.category = wireCategory != nil
    category = TorrentCategoryUtility.normalizeName(wireCategory)
    autoManaged = try c.decodeIfPresent(Bool.self, forKey: .autoManaged)
    let privacy = try c.decodeIfPresent(Bool.self, forKey: .isPrivate)
    isPrivate = privacy ?? false
    isPrivateUnknown =
      try c.decodeIfPresent(Bool.self, forKey: .isPrivateUnknown) ?? (privacy == nil)
    let decodedSizeWhenDone = try c.decodeIfPresent(Int64.self, forKey: .sizeWhenDone)
    sizeWhenDone = max(0, decodedSizeWhenDone ?? decodedTotalSize)
    telemetry.completion =
      (wireLeftUntilDone.map { $0 >= 0 } ?? false)
      && (decodedSizeWhenDone.map { $0 >= 0 } ?? false)
    let wireRecheckProgress = try c.decodeIfPresent(Double.self, forKey: .recheckProgress)
    telemetry.recheck = wireRecheckProgress != nil
    let rawRecheck = wireRecheckProgress ?? 0
    recheckProgress = rawRecheck.isFinite ? min(max(rawRecheck, 0), 1) : 0
    let wirePeersConnected = try c.decodeIfPresent(Int.self, forKey: .peersConnected)
    telemetry.peersConnected = wirePeersConnected != nil
    peersConnected = max(0, wirePeersConnected ?? 0)
    peersSendingToUs = max(0, try c.decodeIfPresent(Int.self, forKey: .peersSendingToUs) ?? 0)
    peersGettingFromUs = max(0, try c.decodeIfPresent(Int.self, forKey: .peersGettingFromUs) ?? 0)
    peers = try c.decodeIfPresent([TorrentPeer].self, forKey: .peers) ?? []
    pieces = try c.decodeIfPresent(String.self, forKey: .pieces)
    pieceCount = max(0, try c.decodeIfPresent(Int.self, forKey: .pieceCount) ?? 0)
    pieceSize = max(0, try c.decodeIfPresent(Int64.self, forKey: .pieceSize) ?? 0)
    let wireSecondsSeeding = try c.decodeIfPresent(Int64.self, forKey: .secondsSeeding)
    telemetry.seedingTime = wireSecondsSeeding != nil
    secondsSeeding = max(0, wireSecondsSeeding ?? 0)
    secondsDownloading = max(0, try c.decodeIfPresent(Int64.self, forKey: .secondsDownloading) ?? 0)
    let rawDoneDate = try c.decodeIfPresent(TimeInterval.self, forKey: .doneDate) ?? 0
    doneDate = rawDoneDate.isFinite ? max(0, rawDoneDate) : 0
    let rawActivityDate = try c.decodeIfPresent(TimeInterval.self, forKey: .activityDate) ?? 0
    activityDate = rawActivityDate.isFinite ? max(0, rawActivityDate) : 0
    seedRatioLimit = try c.decodeIfPresent(Double.self, forKey: .seedRatioLimit) ?? 2.0
    seedRatioMode = try c.decodeIfPresent(SeedLimitMode.self, forKey: .seedRatioMode) ?? .global
    seedIdleLimit = max(0, try c.decodeIfPresent(Int.self, forKey: .seedIdleLimit) ?? 30)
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

  /// Encodes the torrent using canonical `TorrentID` and optional `transmissionID`.
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encodeIfPresent(transmissionID, forKey: .transmissionID)
    if telemetry.name { try c.encode(name, forKey: .name) }
    if telemetry.status { try c.encode(status, forKey: .status) }
    if telemetry.progress { try c.encode(percentDone, forKey: .percentDone) }
    try c.encode(totalSize, forKey: .totalSize)
    if telemetry.completion { try c.encode(leftUntilDone, forKey: .leftUntilDone) }
    if telemetry.download { try c.encode(rateDownload, forKey: .rateDownload) }
    if telemetry.upload { try c.encode(rateUpload, forKey: .rateUpload) }
    if telemetry.ratio { try c.encode(uploadRatio, forKey: .uploadRatio) }
    if telemetry.uploadedEver { try c.encode(uploadedEver, forKey: .uploadedEver) }
    try c.encode(downloadedEver, forKey: .downloadedEver)
    try c.encode(eta, forKey: .eta)
    try c.encode(error, forKey: .error)
    try c.encode(errorString, forKey: .errorString)
    if telemetry.downloadDir { try c.encode(downloadDir, forKey: .downloadDir) }
    if telemetry.addedDate { try c.encode(addedDate, forKey: .addedDate) }
    if telemetry.trackerStats { try c.encode(trackerStats, forKey: .trackerStats) }
    try c.encode(files, forKey: .files)
    try c.encode(fileStats, forKey: .fileStats)
    if telemetry.labels { try c.encode(labels, forKey: .labels) }
    if telemetry.category { try c.encode(category ?? "", forKey: .category) }
    try c.encodeIfPresent(autoManaged, forKey: .autoManaged)
    try c.encode(hashString, forKey: .hashString)
    try c.encode(isPrivate, forKey: .isPrivate)
    try c.encode(isPrivateUnknown, forKey: .isPrivateUnknown)
    if telemetry.completion { try c.encode(sizeWhenDone, forKey: .sizeWhenDone) }
    if telemetry.recheck { try c.encode(recheckProgress, forKey: .recheckProgress) }
    if telemetry.peersConnected { try c.encode(peersConnected, forKey: .peersConnected) }
    try c.encode(peersSendingToUs, forKey: .peersSendingToUs)
    try c.encode(peersGettingFromUs, forKey: .peersGettingFromUs)
    try c.encode(peers, forKey: .peers)
    try c.encodeIfPresent(pieces, forKey: .pieces)
    try c.encode(pieceCount, forKey: .pieceCount)
    try c.encode(pieceSize, forKey: .pieceSize)
    if telemetry.seedingTime { try c.encode(secondsSeeding, forKey: .secondsSeeding) }
    try c.encode(secondsDownloading, forKey: .secondsDownloading)
    try c.encode(doneDate, forKey: .doneDate)
    try c.encode(activityDate, forKey: .activityDate)
    try c.encode(seedRatioLimit, forKey: .seedRatioLimit)
    try c.encode(seedRatioMode, forKey: .seedRatioMode)
    try c.encode(seedIdleLimit, forKey: .seedIdleLimit)
    try c.encode(seedIdleMode, forKey: .seedIdleMode)
    try c.encode(downloadLimit, forKey: .downloadLimit)
    try c.encode(downloadLimited, forKey: .downloadLimited)
    try c.encode(uploadLimit, forKey: .uploadLimit)
    try c.encode(uploadLimited, forKey: .uploadLimited)
    try c.encode(honorsSessionLimits, forKey: .honorsSessionLimits)
    try c.encode(bandwidthPriority, forKey: .bandwidthPriority)
    try c.encode(queuePosition, forKey: .queuePosition)
  }

  /// Trimmed daemon `errorString`.
  public var trimmedErrorString: String {
    errorString.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Stable cross-session key derived from `id`.
  public var stableIdentityKey: String {
    id.stableIdentityKey
  }

  /// True when the torrent reports a local or tracker error.
  public var hasError: Bool {
    error != 0 || !trimmedErrorString.isEmpty || hasTrackerAnnounceError
  }

  /// True when the torrent has an active tracker warning or announce error.
  public var hasTrackerAnnounceError: Bool {
    if error == 1 || error == 2 {
      return true
    }
    if error == 0 && !trimmedErrorString.isEmpty {
      return true
    }
    return trackerStats.contains { $0.hasAnnounced && !$0.lastAnnounceSucceeded }
  }

  /// Localized error category label derived from `error`.
  public var errorCategoryLabel: String {
    switch error {
    case 1: return L10n.string("Tracker Warning")
    case 2: return L10n.string("Tracker Error")
    case 3: return L10n.string("Local Error")
    default: return L10n.string("Tracker Error")
    }
  }

  /// Passkey-redacted error summary suitable for UI banners and alerts.
  public var displayErrorMessage: String? {
    if !trimmedErrorString.isEmpty {
      return SensitiveTextRedactor.redactSensitiveText(trimmedErrorString)
    }
    if error == 3 {
      return L10n.format("%@ (code %lld)", errorCategoryLabel, error)
    }
    if let failingTracker = trackerStats.first(where: {
      $0.hasAnnounced && !$0.lastAnnounceSucceeded
    }) {
      let message = failingTracker.redactedLastAnnounceResult
      if !message.isEmpty {
        return message
      }
      return L10n.format("Tracker announce failed (%@)", failingTracker.displayHost)
    }
    if error != 0 {
      for tracker in trackerStats where !tracker.lastAnnounceSucceeded {
        let message = tracker.redactedLastAnnounceResult
        if !message.isEmpty {
          return message
        }
      }
      return L10n.format("%@ (code %lld)", errorCategoryLabel, error)
    }
    return nil
  }

  /// True when upload or download transfer speed is greater than zero.
  public var isActive: Bool {
    rateDownload > 0 || rateUpload > 0
  }

  /// True when every file in the torrent is marked unwanted.
  public var hasAllFilesUnwanted: Bool {
    (totalSize > 0 && sizeWhenDone == 0)
      || (!fileStats.isEmpty && fileStats.allSatisfy { !$0.wanted })
  }

  /// Completed bytes toward selected files.
  public var completedBytes: Int64 {
    if hasAllFilesUnwanted { return 0 }
    let target = sizeWhenDone > 0 ? sizeWhenDone : totalSize
    if target > 0 {
      return max(0, target - leftUntilDone)
    }
    return downloadedEver
  }

  /// Effective selected download size in bytes (`0` when all files are unwanted).
  public var effectiveTotalBytes: Int64 {
    if hasAllFilesUnwanted { return 0 }
    return sizeWhenDone > 0 ? sizeWhenDone : totalSize
  }

  /// Progress fraction shown in UI rows (verification progress while checking).
  public var displayedProgress: Double {
    let raw = status == .check ? recheckProgress : percentDone
    guard raw.isFinite else { return 0 }
    if status != .check && hasAllFilesUnwanted {
      return 0
    }
    return min(max(raw, 0), 1)
  }

  /// Returns true when the torrent carries `label` (case-insensitive).
  public func hasLabel(_ label: String) -> Bool {
    let target = label.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return false }
    return labels.contains { $0.caseInsensitiveCompare(target) == .orderedSame }
  }

  private static func extractTrackerHosts(from trackerStats: [TrackerStat]) -> [String] {
    let sortedStats = trackerStats.enumerated().sorted { lhs, rhs in
      if lhs.element.tier != rhs.element.tier {
        return lhs.element.tier < rhs.element.tier
      }
      return lhs.offset < rhs.offset
    }.map(\.element)

    var seen = Set<String>()
    var hosts: [String] = []
    for stat in sortedStats {
      let fromAnnounce = TrackerHitAndRunOverride.normalizeHost(stat.announce)
      let candidate =
        !fromAnnounce.isEmpty ? fromAnnounce : TrackerHitAndRunOverride.normalizeHost(stat.host)
      if !candidate.isEmpty, seen.insert(candidate).inserted {
        hosts.append(candidate)
      }
    }
    return hosts
  }

  /// True when the selected payload has finished downloading.
  public var isCompleted: Bool {
    guard !hasAllFilesUnwanted, sizeWhenDone > 0, leftUntilDone == 0 else {
      return false
    }
    if doneDate > 0 || status.isSeedingGroup {
      return true
    }
    return percentDone >= 0.9999
  }

  /// Effective share ratio stop threshold considering per-torrent overrides and `session`.
  public func effectiveSeedRatioTarget(session: SessionConfig?) -> Double? {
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

  /// Effective idle seeding stop threshold in minutes considering per-torrent overrides.
  public func effectiveSeedIdleMinutes(session: SessionConfig?) -> Int? {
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

  /// True when tracker membership was reported by the daemon rather than omitted or unprobed.
  public var hasTrackerStatsTelemetry: Bool {
    telemetry.trackerStats
  }

  /// Returns a copy with updated peer telemetry.
  public func withPeers(_ newPeers: [TorrentPeer]) -> Torrent {
    withInspectorDetails(files: files, fileStats: fileStats, peers: newPeers)
  }

  /// Returns a copy merging verified tracker stats and optional confirmed privacy from `detail`.
  public func mergingVerifiedTrackerDetails(from detail: Torrent) -> Torrent {
    let confirmed = isPrivateUnknown && !detail.isPrivateUnknown
    var copy = withInspectorDetails(
      files: files,
      fileStats: fileStats,
      peers: peers,
      trackerStats: detail.trackerStats,
      confirmedPrivacy: confirmed ? detail.isPrivate : nil
    )
    copy.telemetry.trackerStats = copy.telemetry.trackerStats || detail.telemetry.trackerStats
    return copy
  }

  /// Returns a copy with updated inspector fields and optional refreshed tracker stats.
  public func withInspectorDetails(
    files newFiles: [TorrentFile],
    fileStats newFileStats: [TorrentFileStat],
    peers newPeers: [TorrentPeer],
    trackerStats newTrackerStats: [TrackerStat]? = nil,
    confirmedPrivacy: Bool? = nil
  ) -> Torrent {
    var copy = Torrent(
      id: id,
      transmissionID: transmissionID,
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
      trackerStats: newTrackerStats ?? trackerStats,
      files: newFiles,
      fileStats: newFileStats,
      labels: labels,
      category: category,
      autoManaged: autoManaged,
      hashString: hashString,
      isPrivate: confirmedPrivacy ?? isPrivate,
      isPrivateUnknown: confirmedPrivacy == nil && isPrivateUnknown,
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
    copy.telemetry = telemetry
    return copy
  }

  /// Decoded piece map when `pieces` bitfield data is available.
  public var pieceMap: TorrentPieceMap? {
    guard let pieces else { return nil }
    return TorrentPieceMap(
      torrentID: id,
      piecesBase64: pieces,
      pieceCount: pieceCount,
      pieceSize: pieceSize
    )
  }

  /// True when either per-torrent upload or download speed limits are enabled.
  public var hasCustomSpeedLimit: Bool {
    downloadLimited || uploadLimited
  }

  /// Merged file entries combining static `files` with `fileStats`.
  public var fileEntries: [TorrentFileEntry] {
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

  /// True when the torrent carries explicit connected-peer count evidence.
  public var hasPeerCountEvidence: Bool {
    telemetry.peersConnected
  }

  /// True when the torrent carries explicit label list evidence from the daemon.
  public var hasLabelsEvidence: Bool {
    telemetry.labels
  }

  /// Returns `true` when non-volatile fleet browser fields and evidence flags match `other`.
  public func fleetBrowserStructuralFieldsMatch(_ other: Torrent) -> Bool {
    category == other.category
      && telemetry.category == other.telemetry.category
      && isPrivate == other.isPrivate
      && isPrivateUnknown == other.isPrivateUnknown
      && isCompleted == other.isCompleted
      && telemetry.completion == other.telemetry.completion
      && downloadDir == other.downloadDir
      && telemetry.downloadDir == other.telemetry.downloadDir
      && uploadRatio.bitPattern == other.uploadRatio.bitPattern
      && telemetry.ratio == other.telemetry.ratio
      && secondsSeeding == other.secondsSeeding
      && telemetry.seedingTime == other.telemetry.seedingTime
      && uploadedEver == other.uploadedEver
      && telemetry.uploadedEver == other.telemetry.uploadedEver
      && addedDate.bitPattern == other.addedDate.bitPattern
      && telemetry.addedDate == other.telemetry.addedDate
      && transmissionID == other.transmissionID
  }

  /// Returns `true` when volatile fleet browser rate, progress, and peer fields match `other`.
  public func fleetBrowserVolatileFieldsMatch(_ other: Torrent) -> Bool {
    rateDownload == other.rateDownload
      && rateUpload == other.rateUpload
      && displayedProgress.bitPattern == other.displayedProgress.bitPattern
      && peersConnected == other.peersConnected
      && telemetry.peersConnected == other.telemetry.peersConnected
  }

  /// True when the torrent has no assigned category.
  public var isUncategorized: Bool {
    category == nil
  }

  /// Returns `true` when the torrent belongs to the exact category `name`.
  public func hasCategory(_ name: String) -> Bool {
    guard let normalizedTarget = TorrentCategoryUtility.normalizeName(name),
      let current = category
    else {
      return false
    }
    return current == normalizedTarget
  }

  /// Returns a copy with specified fields replaced for optimistic UI updates.
  public func updatingOptimisticFields(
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
    queuePosition: Int? = nil,
    labels: [String]? = nil,
    category: String?? = nil,
    autoManaged: Bool?? = nil
  ) -> Torrent {
    let nextCategory: String? =
      if let category {
        TorrentCategoryUtility.normalizeName(category)
      } else {
        self.category
      }
    let nextAutoManaged: Bool? =
      if let autoManaged {
        autoManaged
      } else {
        self.autoManaged
      }
    var copy = Torrent(
      id: id,
      transmissionID: transmissionID,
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
      labels: labels ?? self.labels,
      category: nextCategory,
      autoManaged: nextAutoManaged,
      hashString: hashString,
      isPrivate: isPrivate,
      isPrivateUnknown: isPrivateUnknown,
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
    copy.telemetry = telemetry
    if status != nil { copy.telemetry.status = true }
    if rateDownload != nil { copy.telemetry.download = true }
    if rateUpload != nil { copy.telemetry.upload = true }
    if category != nil { copy.telemetry.category = true }
    if labels != nil { copy.telemetry.labels = true }
    return copy
  }
}
