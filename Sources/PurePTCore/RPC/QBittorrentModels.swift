import Foundation

/// Parsed qBittorrent WebUI API v2 semantic version (e.g. `2.9.3` or `2.11.0`).
public struct QBittorrentWebAPIVersion: Comparable, Equatable, Sendable {
  /// Major API version.
  public let major: Int
  /// Minor API version.
  public let minor: Int
  /// Patch API version.
  public let patch: Int

  /// Creates a WebAPI version tuple.
  public init(major: Int, minor: Int, patch: Int) {
    self.major = major
    self.minor = minor
    self.patch = patch
  }

  /// Parses a WebAPI version string (for example 2.11.0, v2.9.3, or 2.11.0-alpha.1).
  public init?(parsing raw: String) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      trimmed = String(trimmed.dropFirst())
    }
    if let suffixIndex = trimmed.firstIndex(where: {
      $0 == "-" || $0 == "+" || $0.isWhitespace
    }) {
      trimmed = String(trimmed[..<suffixIndex])
    }
    let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2, parts.count <= 4,
      let major = Int(parts[0]), major >= 0,
      let minor = Int(parts[1]), minor >= 0
    else {
      return nil
    }
    let patch: Int
    if parts.count >= 3 {
      let patchDigits = parts[2].prefix(while: { $0.isNumber })
      guard !patchDigits.isEmpty, let parsedPatch = Int(patchDigits), parsedPatch >= 0 else {
        return nil
      }
      patch = parsedPatch
    } else {
      patch = 0
    }
    self.init(major: major, minor: minor, patch: patch)
  }

  /// True when the daemon uses qBittorrent 5.x `torrents/start` and `torrents/stop` endpoints.
  public var usesV5PauseResumeEndpoints: Bool {
    self >= Self(major: 2, minor: 11, patch: 0)
  }

  /// True when `torrents/setShareLimits` requires `shareLimitAction` (WebAPI `>= 2.12.0`).
  public var requiresShareLimitAction: Bool {
    self >= Self(major: 2, minor: 12, patch: 0)
  }

  /// True when `torrents/editTracker` requires `url` instead of `origUrl` (WebAPI `>= 2.13.0`).
  public var usesEditTrackerURLParam: Bool {
    self >= Self(major: 2, minor: 13, patch: 0)
  }

  /// Compares two semantic WebAPI versions.
  public static func < (lhs: QBittorrentWebAPIVersion, rhs: QBittorrentWebAPIVersion) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    return lhs.patch < rhs.patch
  }
}

/// Wire category object returned by `GET /api/v2/torrents/categories` or `sync/maindata`.
struct QBittorrentCategoryDTO: Decodable, Sendable {
  let name: String?
  let savePath: String?
}

/// Wire response from `GET /api/v2/sync/maindata?rid=<rid>`.
struct QBittorrentSyncMainDataResponse: Decodable, Sendable {
  /// Monotonic response ID for the next incremental delta query.
  let rid: Int
  /// True when the daemon returned a full snapshot instead of a partial delta.
  let fullUpdate: Bool?
  /// Full or partial torrent entries keyed by lowercase infohash.
  let torrents: [String: QBittorrentTorrentPatch]?
  /// Infohashes of torrents removed since the previous `rid`.
  let torrentsRemoved: [String]?
  /// Global transfer and session state patch.
  let serverState: QBittorrentServerStatePatch?
  /// Known tags added or present on the daemon.
  let tags: [String]?
  /// Tags removed since the previous `rid`.
  let tagsRemoved: [String]?
  /// Known categories added or updated on the daemon.
  let categories: [String: QBittorrentCategoryDTO]?
  /// Category names removed since the previous `rid`.
  let categoriesRemoved: [String]?

  enum CodingKeys: String, CodingKey {
    case rid
    case fullUpdate = "full_update"
    case torrents
    case torrentsRemoved = "torrents_removed"
    case serverState = "server_state"
    case tags
    case tagsRemoved = "tags_removed"
    case categories
    case categoriesRemoved = "categories_removed"
  }
}

/// Partial or full torrent object decoded from `sync/maindata` or `torrents/info`.
struct QBittorrentTorrentPatch: Decodable, Sendable {
  let hash: String?
  let infohashV1: String?
  let infohashV2: String?
  let name: String?
  let state: String?
  let progress: Double?
  let size: Int64?
  let totalSize: Int64?
  let amountLeft: Int64?
  let dlspeed: Int64?
  let upspeed: Int64?
  let ratio: Double?
  let uploaded: Int64?
  let downloaded: Int64?
  let eta: Int64?
  let savePath: String?
  let contentPath: String?
  let addedOn: TimeInterval?
  let completionOn: TimeInterval?
  let lastActivity: TimeInterval?
  let timeActive: Int64?
  let seedingTime: Int64?
  let tracker: String?
  let tags: String?
  let category: String?
  let autoTMM: Bool?
  let numSeeds: Int?
  let numLeechs: Int?
  let numComplete: Int?
  let numIncomplete: Int?
  let ratioLimit: Double?
  let seedingTimeLimit: Int?
  let inactiveSeedingTimeLimit: Int?
  let shareLimitAction: String?
  let dlLimit: Int64?
  let upLimit: Int64?
  let priority: Int?
  let trackersCount: Int?
  let isPrivate: Bool?

  enum CodingKeys: String, CodingKey {
    case hash
    case infohashV1 = "infohash_v1"
    case infohashV2 = "infohash_v2"
    case name
    case state
    case progress
    case size
    case totalSize = "total_size"
    case amountLeft = "amount_left"
    case dlspeed
    case upspeed
    case ratio
    case uploaded
    case downloaded
    case eta
    case savePath = "save_path"
    case contentPath = "content_path"
    case addedOn = "added_on"
    case completionOn = "completion_on"
    case lastActivity = "last_activity"
    case timeActive = "time_active"
    case seedingTime = "seeding_time"
    case tracker
    case tags
    case category
    case autoTMM = "auto_tmm"
    case numSeeds = "num_seeds"
    case numLeechs = "num_leechs"
    case numComplete = "num_complete"
    case numIncomplete = "num_incomplete"
    case ratioLimit = "ratio_limit"
    case seedingTimeLimit = "seeding_time_limit"
    case inactiveSeedingTimeLimit = "inactive_seeding_time_limit"
    case shareLimitAction = "share_limit_action"
    case dlLimit = "dl_limit"
    case upLimit = "up_limit"
    case priority
    case trackersCount = "trackers_count"
  }

  private enum PrivacyCodingKeys: String, CodingKey {
    case isPrivate
    case isPrivateSnake = "is_private"
    case isPrivateShort = "private"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    hash = try c.decodeIfPresent(String.self, forKey: .hash)
    infohashV1 = try c.decodeIfPresent(String.self, forKey: .infohashV1)
    infohashV2 = try c.decodeIfPresent(String.self, forKey: .infohashV2)
    name = try c.decodeIfPresent(String.self, forKey: .name)
    state = try c.decodeIfPresent(String.self, forKey: .state)
    progress = try c.decodeIfPresent(Double.self, forKey: .progress)
    size = try c.decodeIfPresent(Int64.self, forKey: .size)
    totalSize = try c.decodeIfPresent(Int64.self, forKey: .totalSize)
    amountLeft = try c.decodeIfPresent(Int64.self, forKey: .amountLeft)
    dlspeed = try c.decodeIfPresent(Int64.self, forKey: .dlspeed)
    upspeed = try c.decodeIfPresent(Int64.self, forKey: .upspeed)
    ratio = try c.decodeIfPresent(Double.self, forKey: .ratio)
    uploaded = try c.decodeIfPresent(Int64.self, forKey: .uploaded)
    downloaded = try c.decodeIfPresent(Int64.self, forKey: .downloaded)
    eta = try c.decodeIfPresent(Int64.self, forKey: .eta)
    savePath = try c.decodeIfPresent(String.self, forKey: .savePath)
    contentPath = try c.decodeIfPresent(String.self, forKey: .contentPath)
    addedOn = try c.decodeIfPresent(TimeInterval.self, forKey: .addedOn)
    completionOn = try c.decodeIfPresent(TimeInterval.self, forKey: .completionOn)
    lastActivity = try c.decodeIfPresent(TimeInterval.self, forKey: .lastActivity)
    timeActive = try c.decodeIfPresent(Int64.self, forKey: .timeActive)
    seedingTime = try c.decodeIfPresent(Int64.self, forKey: .seedingTime)
    tracker = try c.decodeIfPresent(String.self, forKey: .tracker)
    tags = try c.decodeIfPresent(String.self, forKey: .tags)
    category = try c.decodeIfPresent(String.self, forKey: .category)
    autoTMM = try c.decodeIfPresent(Bool.self, forKey: .autoTMM)
    numSeeds = try c.decodeIfPresent(Int.self, forKey: .numSeeds)
    numLeechs = try c.decodeIfPresent(Int.self, forKey: .numLeechs)
    numComplete = try c.decodeIfPresent(Int.self, forKey: .numComplete)
    numIncomplete = try c.decodeIfPresent(Int.self, forKey: .numIncomplete)
    ratioLimit = try c.decodeIfPresent(Double.self, forKey: .ratioLimit)
    seedingTimeLimit = try c.decodeIfPresent(Int.self, forKey: .seedingTimeLimit)
    inactiveSeedingTimeLimit = try c.decodeIfPresent(
      Int.self,
      forKey: .inactiveSeedingTimeLimit
    )
    shareLimitAction = try c.decodeIfPresent(String.self, forKey: .shareLimitAction)
    dlLimit = try c.decodeIfPresent(Int64.self, forKey: .dlLimit)
    upLimit = try c.decodeIfPresent(Int64.self, forKey: .upLimit)
    priority = try c.decodeIfPresent(Int.self, forKey: .priority)
    trackersCount = try c.decodeIfPresent(Int.self, forKey: .trackersCount)

    let p = try decoder.container(keyedBy: PrivacyCodingKeys.self)
    isPrivate =
      try p.decodeIfPresent(Bool.self, forKey: .isPrivate)
      ?? p.decodeIfPresent(Bool.self, forKey: .isPrivateSnake)
      ?? p.decodeIfPresent(Bool.self, forKey: .isPrivateShort)
  }
}

/// Mutable cached snapshot of a single qBittorrent torrent merged across `sync/maindata` deltas.
struct QBittorrentTorrentSnapshot: Sendable {
  var hash: String
  var infohashV1: String?
  var name: String?
  var state: String
  var progress: Double?
  var size: Int64?
  var totalSize: Int64
  var amountLeft: Int64
  var dlspeed: Int64?
  var upspeed: Int64?
  var ratio: Double?
  var uploaded: Int64
  var downloaded: Int64
  var eta: Int64
  var savePath: String
  var contentPath: String
  var addedOn: TimeInterval
  var completionOn: TimeInterval
  var lastActivity: TimeInterval
  var timeActive: Int64
  var seedingTime: Int64?
  var tracker: String
  var tags: String
  var category: String?
  var autoTMM: Bool?
  var numSeeds: Int
  var numLeechs: Int
  var numComplete: Int
  var numIncomplete: Int
  var ratioLimit: Double
  var seedingTimeLimit: Int
  var inactiveSeedingTimeLimit: Int
  var shareLimitAction: String?
  var dlLimit: Int64
  var upLimit: Int64
  var priority: Int
  var trackersCount: Int
  var hasTrackersCount: Bool
  var hasSavePath: Bool
  var hasAddedOn: Bool
  var hasUploaded: Bool
  var hasPeers: Bool
  var hasAmountLeft: Bool
  var hasCategory: Bool
  var hasTags: Bool
  var isPrivate: Bool?

  /// Creates a snapshot from a dictionary key hash and initial patch.
  init(hash: String, patch: QBittorrentTorrentPatch) {
    let patchHash = patch.hash.map(TorrentID.normalize) ?? ""
    let normalizedHash = patchHash.isEmpty ? TorrentID.normalize(hash) : patchHash
    self.hash = normalizedHash
    self.infohashV1 = patch.infohashV1
    self.name = patch.name
    self.state = patch.state ?? ""
    self.progress = patch.progress
    self.size = patch.size
    self.totalSize = patch.totalSize ?? patch.size ?? 0
    self.amountLeft = patch.amountLeft ?? 0
    self.hasAmountLeft = patch.amountLeft.map { $0 >= 0 } ?? false
    self.dlspeed = patch.dlspeed
    self.upspeed = patch.upspeed
    self.ratio = patch.ratio
    self.uploaded = patch.uploaded ?? 0
    self.hasUploaded = patch.uploaded != nil
    self.downloaded = patch.downloaded ?? 0
    self.eta = patch.eta ?? -1
    self.savePath = patch.savePath ?? ""
    self.hasSavePath = patch.savePath != nil
    self.contentPath = patch.contentPath ?? ""
    self.addedOn = patch.addedOn ?? 0
    self.hasAddedOn = patch.addedOn != nil
    self.completionOn = patch.completionOn ?? 0
    self.lastActivity = patch.lastActivity ?? 0
    self.timeActive = patch.timeActive ?? 0
    self.seedingTime = patch.seedingTime
    self.tracker = patch.tracker ?? ""
    self.tags = patch.tags ?? ""
    self.hasTags = patch.tags != nil
    self.category = TorrentCategoryUtility.normalizeName(patch.category)
    self.hasCategory = patch.category != nil
    self.autoTMM = patch.autoTMM
    self.numSeeds = patch.numSeeds ?? 0
    self.numLeechs = patch.numLeechs ?? 0
    self.hasPeers = patch.numSeeds != nil || patch.numLeechs != nil
    self.numComplete = patch.numComplete ?? -1
    self.numIncomplete = patch.numIncomplete ?? -1
    self.ratioLimit = patch.ratioLimit ?? -2
    self.seedingTimeLimit = patch.seedingTimeLimit ?? -2
    self.inactiveSeedingTimeLimit = patch.inactiveSeedingTimeLimit ?? -2
    self.shareLimitAction = Self.normalizeShareLimitAction(patch.shareLimitAction)
    self.dlLimit = patch.dlLimit ?? 0
    self.upLimit = patch.upLimit ?? 0
    self.priority = patch.priority ?? 0
    self.trackersCount = patch.trackersCount ?? 0
    self.hasTrackersCount = patch.trackersCount != nil
    self.isPrivate = patch.isPrivate
  }

  /// Applies a partial delta patch in place, preserving unchanged fields.
  mutating func apply(_ patch: QBittorrentTorrentPatch) {
    if let infohashV1 = patch.infohashV1 { self.infohashV1 = infohashV1 }
    if let name = patch.name { self.name = name }
    if let state = patch.state { self.state = state }
    if let progress = patch.progress { self.progress = progress }
    if let size = patch.size { self.size = size }
    if let totalSize = patch.totalSize { self.totalSize = totalSize }
    if let amountLeft = patch.amountLeft {
      self.amountLeft = amountLeft
      self.hasAmountLeft = amountLeft >= 0
    }
    if let dlspeed = patch.dlspeed { self.dlspeed = dlspeed }
    if let upspeed = patch.upspeed { self.upspeed = upspeed }
    if let ratio = patch.ratio { self.ratio = ratio }
    if let uploaded = patch.uploaded {
      self.uploaded = uploaded
      self.hasUploaded = true
    }
    if let downloaded = patch.downloaded { self.downloaded = downloaded }
    if let eta = patch.eta { self.eta = eta }
    if let savePath = patch.savePath {
      self.savePath = savePath
      self.hasSavePath = true
    }
    if let contentPath = patch.contentPath { self.contentPath = contentPath }
    if let addedOn = patch.addedOn {
      self.addedOn = addedOn
      self.hasAddedOn = true
    }
    if let completionOn = patch.completionOn { self.completionOn = completionOn }
    if let lastActivity = patch.lastActivity { self.lastActivity = lastActivity }
    if let timeActive = patch.timeActive { self.timeActive = timeActive }
    if let seedingTime = patch.seedingTime { self.seedingTime = seedingTime }
    if let tracker = patch.tracker { self.tracker = tracker }
    if let tags = patch.tags {
      self.tags = tags
      self.hasTags = true
    }
    if let category = patch.category {
      self.category = TorrentCategoryUtility.normalizeName(category)
      self.hasCategory = true
    }
    if let autoTMM = patch.autoTMM { self.autoTMM = autoTMM }
    if let numSeeds = patch.numSeeds {
      self.numSeeds = numSeeds
      self.hasPeers = true
    }
    if let numLeechs = patch.numLeechs {
      self.numLeechs = numLeechs
      self.hasPeers = true
    }
    if let numComplete = patch.numComplete { self.numComplete = numComplete }
    if let numIncomplete = patch.numIncomplete { self.numIncomplete = numIncomplete }
    if let ratioLimit = patch.ratioLimit { self.ratioLimit = ratioLimit }
    if let seedingTimeLimit = patch.seedingTimeLimit {
      self.seedingTimeLimit = seedingTimeLimit
    }
    if let inactiveSeedingTimeLimit = patch.inactiveSeedingTimeLimit {
      self.inactiveSeedingTimeLimit = inactiveSeedingTimeLimit
    }
    if let shareLimitAction = patch.shareLimitAction {
      self.shareLimitAction = Self.normalizeShareLimitAction(shareLimitAction)
    }
    if let dlLimit = patch.dlLimit { self.dlLimit = dlLimit }
    if let upLimit = patch.upLimit { self.upLimit = upLimit }
    if let priority = patch.priority { self.priority = priority }
    if let trackersCount = patch.trackersCount {
      self.trackersCount = trackersCount
      self.hasTrackersCount = true
    }
    if let isPrivate = patch.isPrivate { self.isPrivate = isPrivate }
  }

  /// Normalizes a raw `share_limit_action` string, returning `nil` when empty or absent.
  static func normalizeShareLimitAction(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  /// Parsed list of normalized tags from comma-separated `tags`.
  var parsedTags: [String] {
    let raw =
      tags
      .split(separator: ",")
      .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    return TorrentLabelUtility.normalizeList(raw)
  }

  /// Converts this snapshot and optional inspector details into a PurePT `Torrent`.
  func toTorrent(
    cachedTrackers: [TrackerStat]? = nil,
    preservePrimaryTracker: Bool = false,
    properties: QBittorrentTorrentProperties? = nil,
    inferredPrivate: Bool? = nil,
    files: [TorrentFile] = [],
    fileStats: [TorrentFileStat] = [],
    peers: [TorrentPeer] = [],
    pieces: String? = nil
  ) -> Torrent {
    let id =
      TorrentID(validating: hash)
      ?? TorrentID(validating: infohashV1 ?? "")
      ?? .fallback(transmissionID: Self.nonTrappingFallbackID(for: hash))

    let wireStatus = Self.recognizedStatus(state)
    let mappedStatus = wireStatus ?? .stopped
    var resolvedError = (state == "error" || state == "missingFiles") ? 3 : 0
    var resolvedErrorString =
      state == "missingFiles"
      ? L10n.string("Missing files on disk.")
      : (state == "error" ? L10n.string("Torrent reported an error.") : "")

    let clampedTotalSize = max(0, totalSize > 0 ? totalSize : (size ?? 0))
    let clampedSizeWhenDone = max(0, size ?? clampedTotalSize)
    let clampedEta: Int64 = (eta < 0 || eta >= 8_640_000) ? -1 : eta

    let trackerStats: [TrackerStat]
    var hasCompleteTrackerStats = true
    if let cachedTrackers, !cachedTrackers.isEmpty {
      // Partial tracker responses must not drop a known H&R rule from the overview.
      if preservePrimaryTracker, !tracker.isEmpty,
        !cachedTrackers.contains(where: { $0.announce == tracker }),
        let primary = Self.syntheticPrimaryTracker(
          from: tracker, numComplete: numComplete, numIncomplete: numIncomplete)
      {
        trackerStats = [primary] + cachedTrackers
      } else {
        trackerStats = cachedTrackers
      }
    } else if let synthetic = Self.syntheticPrimaryTracker(
      from: tracker,
      numComplete: numComplete,
      numIncomplete: numIncomplete
    ) {
      trackerStats = [synthetic]
    } else {
      trackerStats = []
      if !hasTrackersCount || trackersCount != 0 {
        hasCompleteTrackerStats = false
      }
    }

    if resolvedError == 0,
      let failingTracker = trackerStats.first(where: {
        $0.hasAnnounced && !$0.lastAnnounceSucceeded
      })
    {
      resolvedError = 2
      resolvedErrorString = SensitiveTextRedactor.redactSensitiveText(
        failingTracker.lastAnnounceResult
      )
    }

    let (dlLimited, dlCapKB) = Self.bytesPerSecondToKiB(dlLimit)
    let (upLimited, upCapKB) = Self.bytesPerSecondToKiB(upLimit)

    let ratioMode: SeedLimitMode
    let effectiveRatioLimit: Double
    if ratioLimit == -1 {
      ratioMode = .unlimited
      effectiveRatioLimit = 2.0
    } else if ratioLimit >= 0 && ratioLimit.isFinite {
      ratioMode = .single
      effectiveRatioLimit = ratioLimit
    } else {
      ratioMode = .global
      effectiveRatioLimit = 2.0
    }

    let idleMode: SeedLimitMode
    let effectiveIdleLimit: Int
    if inactiveSeedingTimeLimit == -1 {
      idleMode = .unlimited
      effectiveIdleLimit = 30
    } else if inactiveSeedingTimeLimit > 0 {
      idleMode = .single
      effectiveIdleLimit = inactiveSeedingTimeLimit
    } else {
      idleMode = .global
      effectiveIdleLimit = 30
    }

    let explicitOrInferredPrivate = properties?.isPrivate ?? isPrivate ?? inferredPrivate
    let resolvedPieceCount = max(0, properties?.piecesNum ?? 0)
    let resolvedPieceSize = max(0, properties?.pieceSize ?? 0)
    let resolvedDownloadDir = !savePath.isEmpty ? savePath : (properties?.savePath ?? "")
    let validProgress = progress.flatMap { $0.isFinite ? $0 : nil }
    let resolvedRecheck: Double = mappedStatus == .check ? (validProgress ?? 0) : 0

    let downloadingSeconds = max(0, timeActive - (seedingTime ?? 0))
    let clampedDoneDate = completionOn > 0 ? completionOn : 0
    let clampedActivityDate = lastActivity > 0 ? lastActivity : 0

    let validRatio = ratio.flatMap { $0.isFinite ? $0 : nil }
    var torrent = Torrent(
      id: id,
      transmissionID: nil,
      name: name ?? "Untitled Torrent",
      status: mappedStatus,
      percentDone: validProgress ?? 0,
      totalSize: clampedTotalSize,
      leftUntilDone: max(0, amountLeft),
      rateDownload: max(0, dlspeed ?? 0),
      rateUpload: max(0, upspeed ?? 0),
      uploadRatio: validRatio ?? 0,
      uploadedEver: max(0, uploaded),
      downloadedEver: max(0, downloaded),
      eta: clampedEta,
      error: resolvedError,
      errorString: resolvedErrorString,
      downloadDir: resolvedDownloadDir,
      addedDate: addedOn,
      trackerStats: trackerStats,
      files: files,
      fileStats: fileStats,
      labels: parsedTags,
      category: category,
      autoManaged: autoTMM,
      hashString: hash,
      isPrivate: explicitOrInferredPrivate ?? false,
      isPrivateUnknown: explicitOrInferredPrivate == nil,
      sizeWhenDone: clampedSizeWhenDone,
      recheckProgress: resolvedRecheck,
      peersConnected: max(0, numSeeds + numLeechs),
      peersSendingToUs: max(0, numSeeds),
      peersGettingFromUs: max(0, numLeechs),
      peers: peers,
      pieces: pieces,
      pieceCount: resolvedPieceCount,
      pieceSize: resolvedPieceSize,
      secondsSeeding: seedingTime ?? 0,
      secondsDownloading: downloadingSeconds,
      doneDate: clampedDoneDate,
      activityDate: clampedActivityDate,
      seedRatioLimit: effectiveRatioLimit,
      seedRatioMode: ratioMode,
      seedIdleLimit: effectiveIdleLimit,
      seedIdleMode: idleMode,
      downloadLimit: dlCapKB,
      downloadLimited: dlLimited,
      uploadLimit: upCapKB,
      uploadLimited: upLimited,
      honorsSessionLimits: true,
      bandwidthPriority: .normal,
      queuePosition: max(0, priority)
    )
    torrent.telemetry = .init(
      name: name != nil, status: wireStatus != nil, progress: validProgress != nil,
      recheck: validProgress != nil,
      download: dlspeed != nil,
      upload: upspeed != nil, ratio: validRatio != nil, seedingTime: seedingTime != nil,
      trackerStats: hasCompleteTrackerStats,
      downloadDir: hasSavePath || properties?.savePath != nil,
      addedDate: hasAddedOn,
      uploadedEver: hasUploaded,
      peersConnected: hasPeers,
      completion: hasAmountLeft && (size.map { $0 >= 0 } ?? (totalSize > 0)),
      category: hasCategory,
      labels: hasTags
    )
    return torrent
  }

  /// Returns `true` when `state` maps to `.stopped` (paused, stopped, error, or unknown).
  var isStoppedStatus: Bool {
    Self.mapStatus(state) == .stopped
  }

  /// Maps qBittorrent 4.x and 5.x `state` strings to `TorrentStatus`.
  static func mapStatus(_ state: String) -> TorrentStatus {
    recognizedStatus(state) ?? .stopped
  }

  private static func recognizedStatus(_ state: String) -> TorrentStatus? {
    switch state {
    case "pausedDL", "pausedUP", "stoppedDL", "stoppedUP", "error", "missingFiles":
      return .stopped
    case "checkingDL", "checkingUP", "checkingResumeData", "moving":
      return .check
    case "queuedDL":
      return .downloadWait
    case "queuedUP":
      return .seedWait
    case "downloading", "forcedDL", "stalledDL", "metaDL", "forcedMetaDL", "allocating":
      return .download
    case "uploading", "forcedUP", "stalledUP":
      return .seed
    default:
      return nil
    }
  }

  /// Converts qBittorrent bytes/sec limit (`<= 0` unlimited) to `(limited, KiB/s)`.
  static func bytesPerSecondToKiB(_ bytesPerSecond: Int64) -> (Bool, Int) {
    guard bytesPerSecond > 0 else { return (false, 0) }
    let kib = max(1, Int(min(Int64(Int.max), (bytesPerSecond + 512) / 1024)))
    return (true, kib)
  }

  /// Converts KiB/s limit to bytes/sec, guarding against integer overflow.
  static func kibToBytesPerSecond(_ kib: Int) -> Int64 {
    guard kib > 0 else { return 0 }
    let (bytes, overflow) = Int64(kib).multipliedReportingOverflow(by: 1024)
    return overflow ? Int64.max : bytes
  }

  /// Converts an arbitrary seed string into a deterministic non-negative `Int` without trapping.
  static func nonTrappingFallbackID(for seed: String) -> Int {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in seed.utf8 {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    return Int(UInt(truncatingIfNeeded: hash) & UInt(Int.max))
  }

  private static func syntheticPrimaryTracker(
    from rawTracker: String,
    numComplete: Int = -1,
    numIncomplete: Int = -1
  ) -> TrackerStat? {
    let trimmed = rawTracker.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("** [") else { return nil }
    let host = TrackerHitAndRunOverride.normalizeHost(trimmed)
    return TrackerStat(
      id: QBittorrentTrackerID.syntheticID(for: rawTracker),
      announce: rawTracker,
      scrape: "",
      host: host,
      tier: 0,
      lastAnnounceSucceeded: true,
      lastAnnounceResult: "",
      lastAnnounceTime: 0,
      lastAnnouncePeerCount: 0,
      nextAnnounceTime: 0,
      seederCount: numComplete >= 0 ? numComplete : -1,
      leecherCount: numIncomplete >= 0 ? numIncomplete : -1,
      downloadCount: -1,
      hasAnnounced: true,
      announceState: 0
    )
  }
}

/// Partial `server_state` patch decoded from `sync/maindata`.
struct QBittorrentServerStatePatch: Decodable, Sendable {
  let dlInfoSpeed: Int64?
  let upInfoSpeed: Int64?
  let dlInfoData: Int64?
  let upInfoData: Int64?
  let alltimeDl: Int64?
  let alltimeUl: Int64?
  let freeSpaceOnDisk: Int64?
  let useAltSpeedLimits: Bool?
  let connectionStatus: String?

  enum CodingKeys: String, CodingKey {
    case dlInfoSpeed = "dl_info_speed"
    case upInfoSpeed = "up_info_speed"
    case dlInfoData = "dl_info_data"
    case upInfoData = "up_info_data"
    case alltimeDl = "alltime_dl"
    case alltimeUl = "alltime_ul"
    case freeSpaceOnDisk = "free_space_on_disk"
    case useAltSpeedLimits = "use_alt_speed_limits"
    case connectionStatus = "connection_status"
  }
}

/// Cached global server state merged across `sync/maindata` deltas.
struct QBittorrentServerState: Sendable {
  var rateAvailability = TorrentDeltaResponse.RateAvailability()
  var dlInfoSpeed: Int64 = 0
  var upInfoSpeed: Int64 = 0
  var dlInfoData: Int64 = 0
  var upInfoData: Int64 = 0
  var alltimeDl: Int64 = 0
  var alltimeUl: Int64 = 0
  var freeSpaceOnDisk: Int64 = -1
  var useAltSpeedLimits: Bool = false
  var connectionStatus: String = "disconnected"

  /// Creates an empty server state snapshot.
  init() {}

  /// Applies a partial `server_state` patch in place.
  mutating func apply(_ patch: QBittorrentServerStatePatch) {
    if let dlInfoSpeed = patch.dlInfoSpeed {
      rateAvailability.download = true
      self.dlInfoSpeed = max(0, dlInfoSpeed)
    }
    if let upInfoSpeed = patch.upInfoSpeed {
      rateAvailability.upload = true
      self.upInfoSpeed = max(0, upInfoSpeed)
    }
    if let dlInfoData = patch.dlInfoData { self.dlInfoData = max(0, dlInfoData) }
    if let upInfoData = patch.upInfoData { self.upInfoData = max(0, upInfoData) }
    if let alltimeDl = patch.alltimeDl { self.alltimeDl = max(0, alltimeDl) }
    if let alltimeUl = patch.alltimeUl { self.alltimeUl = max(0, alltimeUl) }
    if let freeSpace = patch.freeSpaceOnDisk { self.freeSpaceOnDisk = freeSpace }
    if let altSpeed = patch.useAltSpeedLimits { self.useAltSpeedLimits = altSpeed }
    if let status = patch.connectionStatus { self.connectionStatus = status }
  }

  /// Builds `SessionStats` from this server state and precomputed torrent counts.
  func toSessionStats(totalCount: Int, pausedCount: Int) -> SessionStats {
    let safeTotal = max(0, totalCount)
    let safePaused = min(safeTotal, max(0, pausedCount))
    let activeCount = safeTotal - safePaused
    return SessionStats(
      activeTorrentCount: activeCount,
      downloadSpeed: dlInfoSpeed,
      pausedTorrentCount: safePaused,
      torrentCount: safeTotal,
      uploadSpeed: upInfoSpeed,
      cumulativeStats: UsageStats(
        uploadedBytes: max(0, alltimeUl),
        downloadedBytes: max(0, alltimeDl)
      ),
      currentStats: UsageStats(
        uploadedBytes: max(0, upInfoData),
        downloadedBytes: max(0, dlInfoData)
      )
    )
  }

  /// Builds `SessionStats` from this server state and the current cached torrent snapshots.
  func toSessionStats(torrents: [QBittorrentTorrentSnapshot]) -> SessionStats {
    let pausedCount = torrents.reduce(0) { count, snapshot in
      count + (snapshot.isStoppedStatus ? 1 : 0)
    }
    return toSessionStats(totalCount: torrents.count, pausedCount: pausedCount)
  }
}

/// Wire response from `GET /api/v2/transfer/info`.
struct QBittorrentTransferInfo: Decodable, Sendable {
  let dlInfoSpeed: Int64?
  let upInfoSpeed: Int64?
  let dlInfoData: Int64?
  let upInfoData: Int64?
  let connectionStatus: String?

  enum CodingKeys: String, CodingKey {
    case dlInfoSpeed = "dl_info_speed"
    case upInfoSpeed = "up_info_speed"
    case dlInfoData = "dl_info_data"
    case upInfoData = "up_info_data"
    case connectionStatus = "connection_status"
  }
}

/// Wire response from `GET /api/v2/app/preferences`.
struct QBittorrentPreferences: Decodable, Sendable {
  let savePath: String?
  let tempPathEnabled: Bool?
  let tempPath: String?
  let incompleteFilesExt: Bool?
  let dht: Bool?
  let pex: Bool?
  let lsd: Bool?
  let listenPort: Int?
  let randomPort: Bool?
  let upnp: Bool?
  let dlLimit: Int64?
  let upLimit: Int64?
  let altDlLimit: Int64?
  let altUpLimit: Int64?
  let schedulerEnabled: Bool?
  let scheduleFromHour: Int?
  let scheduleFromMin: Int?
  let scheduleToHour: Int?
  let scheduleToMin: Int?
  let schedulerDays: Int?
  let maxRatioEnabled: Bool?
  let maxRatio: Double?
  let maxInactiveSeedingTimeEnabled: Bool?
  let maxInactiveSeedingTime: Int?
  let encryption: Int?
  let bittorrentProtocol: Int?
  let maxConnec: Int?
  let maxConnecPerTorrent: Int?
  let queueingEnabled: Bool?
  let maxActiveDownloads: Int?
  let maxActiveUploads: Int?
  let diskCache: Int?

  enum CodingKeys: String, CodingKey {
    case savePath = "save_path"
    case tempPathEnabled = "temp_path_enabled"
    case tempPath = "temp_path"
    case incompleteFilesExt = "incomplete_files_ext"
    case dht
    case pex
    case lsd
    case listenPort = "listen_port"
    case randomPort = "random_port"
    case upnp
    case dlLimit = "dl_limit"
    case upLimit = "up_limit"
    case altDlLimit = "alt_dl_limit"
    case altUpLimit = "alt_up_limit"
    case schedulerEnabled = "scheduler_enabled"
    case scheduleFromHour = "schedule_from_hour"
    case scheduleFromMin = "schedule_from_min"
    case scheduleToHour = "schedule_to_hour"
    case scheduleToMin = "schedule_to_min"
    case schedulerDays = "scheduler_days"
    case maxRatioEnabled = "max_ratio_enabled"
    case maxRatio = "max_ratio"
    case maxInactiveSeedingTimeEnabled = "max_inactive_seeding_time_enabled"
    case maxInactiveSeedingTime = "max_inactive_seeding_time"
    case encryption
    case bittorrentProtocol = "bittorrent_protocol"
    case maxConnec = "max_connec"
    case maxConnecPerTorrent = "max_connec_per_torrent"
    case queueingEnabled = "queueing_enabled"
    case maxActiveDownloads = "max_active_downloads"
    case maxActiveUploads = "max_active_uploads"
    case diskCache = "disk_cache"
  }

  /// Converts qBittorrent preferences into a fail-closed `SessionConfig`.
  func toSessionConfig(version: String, altSpeedEnabled: Bool) -> SessionConfig {
    let (dlLimited, dlKB) = QBittorrentTorrentSnapshot.bytesPerSecondToKiB(dlLimit ?? 0)
    let (upLimited, upKB) = QBittorrentTorrentSnapshot.bytesPerSecondToKiB(upLimit ?? 0)
    let (_, altDlKB) = QBittorrentTorrentSnapshot.bytesPerSecondToKiB(altDlLimit ?? 0)
    let (_, altUpKB) = QBittorrentTorrentSnapshot.bytesPerSecondToKiB(altUpLimit ?? 0)

    let beginMinutes = (max(0, scheduleFromHour ?? 9) * 60) + max(0, scheduleFromMin ?? 0)
    let endMinutes = (max(0, scheduleToHour ?? 17) * 60) + max(0, scheduleToMin ?? 0)
    let dayMask = Self.mapSchedulerDaysToBitmask(schedulerDays ?? 0)

    let mappedEncryption: PeerEncryptionMode
    switch encryption ?? 0 {
    case 1:
      mappedEncryption = .required
    case 2:
      mappedEncryption = .tolerated
    default:
      mappedEncryption = .preferred
    }

    // bittorrent_protocol: 0 = TCP + uTP, 1 = TCP only, 2 = uTP only
    let rawProtocol = bittorrentProtocol ?? 0
    let mappedProtocol = BittorrentTransportProtocol(rawValue: rawProtocol)
    let utpEnabled = rawProtocol != 1

    // disk_cache: -1 = automatic, 0 = disabled, >0 = explicit MB
    let rawDiskCache = diskCache ?? 64
    let diskCacheAutomatic = rawDiskCache < 0
    let cacheSizeMB = max(0, rawDiskCache)

    return SessionConfig(
      version: version,
      rpcVersion: 0,
      downloadDir: savePath ?? "",
      dhtEnabled: dht ?? true,
      pexEnabled: pex ?? true,
      lpdEnabled: lsd ?? true,
      peerPort: listenPort ?? 6881,
      speedLimitDownEnabled: dlLimited,
      speedLimitDown: dlKB,
      speedLimitUpEnabled: upLimited,
      speedLimitUp: upKB,
      altSpeedEnabled: altSpeedEnabled,
      altSpeedDown: altDlKB,
      altSpeedUp: altUpKB,
      altSpeedTimeEnabled: schedulerEnabled ?? false,
      altSpeedTimeBegin: beginMinutes,
      altSpeedTimeEnd: endMinutes,
      altSpeedTimeDay: dayMask,
      seedRatioLimit: maxRatio ?? 2.0,
      seedRatioLimited: maxRatioEnabled ?? false,
      idleSeedingLimit: max(0, maxInactiveSeedingTime ?? 30),
      idleSeedingLimitEnabled: maxInactiveSeedingTimeEnabled ?? false,
      peerPortRandomOnStart: randomPort ?? false,
      portForwardingEnabled: upnp ?? false,
      utpEnabled: utpEnabled,
      bittorrentProtocol: mappedProtocol,
      encryption: mappedEncryption,
      peerLimitGlobal: max(0, maxConnec ?? 200),
      peerLimitPerTorrent: max(0, maxConnecPerTorrent ?? 50),
      downloadQueueEnabled: queueingEnabled ?? true,
      downloadQueueSize: max(0, maxActiveDownloads ?? 5),
      seedQueueEnabled: queueingEnabled ?? false,
      seedQueueSize: max(0, maxActiveUploads ?? 5),
      incompleteDirEnabled: tempPathEnabled ?? false,
      incompleteDir: tempPath ?? "",
      renamePartialFiles: incompleteFilesExt ?? false,
      cacheSizeMB: cacheSizeMB,
      diskCacheAutomatic: diskCacheAutomatic,
      discoveryFlagsAvailability: PeerDiscoveryFlagAvailability(
        dhtReported: dht != nil,
        pexReported: pex != nil,
        lpdReported: lsd != nil
      )
    )
  }

  /// Maps qBittorrent `scheduler_days` enum (`0..9`) to `AltSpeedScheduleDays` bitmask.
  static func mapSchedulerDaysToBitmask(_ schedulerDays: Int) -> Int {
    switch schedulerDays {
    case 0: return AltSpeedScheduleDays.everyDay.rawValue
    case 1: return AltSpeedScheduleDays.weekdays.rawValue
    case 2: return AltSpeedScheduleDays.weekends.rawValue
    case 3: return AltSpeedScheduleDays.monday.rawValue
    case 4: return AltSpeedScheduleDays.tuesday.rawValue
    case 5: return AltSpeedScheduleDays.wednesday.rawValue
    case 6: return AltSpeedScheduleDays.thursday.rawValue
    case 7: return AltSpeedScheduleDays.friday.rawValue
    case 8: return AltSpeedScheduleDays.saturday.rawValue
    case 9: return AltSpeedScheduleDays.sunday.rawValue
    default: return AltSpeedScheduleDays.everyDay.rawValue
    }
  }

  /// Maps `AltSpeedScheduleDays` bitmask to qBittorrent `scheduler_days` enum (`0..9`).
  static func mapBitmaskToSchedulerDays(_ bitmask: Int) -> Int {
    let days = AltSpeedScheduleDays(rawValue: bitmask & AltSpeedScheduleDays.allMask)
    if days == .weekdays { return 1 }
    if days == .weekends { return 2 }
    if days == .monday { return 3 }
    if days == .tuesday { return 4 }
    if days == .wednesday { return 5 }
    if days == .thursday { return 6 }
    if days == .friday { return 7 }
    if days == .saturday { return 8 }
    if days == .sunday { return 9 }
    return 0
  }
}

/// Deterministic non-negative synthetic tracker ID generator for uninspected trackers.
enum QBittorrentTrackerID {
  /// Returns a 30-bit FNV-1a hash OR'd with `0x4000_0000` (positive, `>= 1_073_741_824`).
  static func syntheticID(for announceURL: String) -> Int {
    var hash: UInt32 = 2_166_136_261
    for byte in announceURL.utf8 {
      hash ^= UInt32(byte)
      hash &*= 16_777_619
    }
    return Int((hash & 0x3FFF_FFFF) | 0x4000_0000)
  }
}

/// Wire response item from `GET /api/v2/torrents/trackers`.
struct QBittorrentTrackerDTO: Decodable, Sendable {
  let url: String
  let status: Int?
  let tier: Int?
  let numPeers: Int?
  let numSeeds: Int?
  let numLeeches: Int?
  let numDownloaded: Int?
  let msg: String?

  enum CodingKeys: String, CodingKey {
    case url
    case status
    case tier
    case numPeers = "num_peers"
    case numSeeds = "num_seeds"
    case numLeeches = "num_leeches"
    case numDownloaded = "num_downloaded"
    case msg
  }

  /// True for synthetic `[DHT]`, `[PeX]`, and `[LSD]` rows that must be filtered out.
  var isSyntheticPseudoTracker: Bool {
    (tier ?? 0) < 0 || url.hasPrefix("** [")
  }

  /// Infers torrent privacy from synthetic `[DHT]`/`[PeX]`/`[LSD]` rows when available.
  var inferredPrivateFromPseudoTracker: Bool? {
    guard isSyntheticPseudoTracker else { return nil }
    if (msg ?? "").localizedCaseInsensitiveContains("private") {
      return true
    }
    let statusCode = status ?? 0
    if statusCode == 2 || statusCode == 3 {
      return false
    }
    return nil
  }

  /// Converts a real tracker row into a `TrackerStat` with index-based ID.
  func toTrackerStat(index: Int) -> TrackerStat {
    let host = TrackerHitAndRunOverride.normalizeHost(url)
    let statusCode = status ?? 0
    let hasAnnounced: Bool
    let succeeded: Bool
    let announceState: Int
    switch statusCode {
    case 2:
      hasAnnounced = true
      succeeded = true
      announceState = 3
    case 4:
      hasAnnounced = true
      succeeded = false
      announceState = 0
    case 3:
      hasAnnounced = false
      succeeded = false
      announceState = 1
    default:
      hasAnnounced = false
      succeeded = false
      announceState = 0
    }
    return TrackerStat(
      id: index,
      announce: url,
      scrape: "",
      host: host,
      tier: max(0, tier ?? 0),
      lastAnnounceSucceeded: succeeded,
      lastAnnounceResult: msg ?? "",
      lastAnnounceTime: 0,
      lastAnnouncePeerCount: max(0, numPeers ?? 0),
      nextAnnounceTime: 0,
      seederCount: numSeeds ?? -1,
      leecherCount: numLeeches ?? -1,
      downloadCount: numDownloaded ?? -1,
      hasAnnounced: hasAnnounced,
      announceState: announceState
    )
  }
}

/// Wire response item from `GET /api/v2/torrents/files`.
struct QBittorrentFileDTO: Decodable, Sendable {
  let index: Int?
  let name: String
  let size: Int64
  let progress: Double
  let priority: Int

  /// Converts a qBittorrent file entry into `(TorrentFile, TorrentFileStat)`.
  func toFileAndStat() -> (TorrentFile, TorrentFileStat) {
    let clampedSize = max(0, size)
    let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
    let completed = Int64((Double(clampedSize) * clampedProgress).rounded())
    let file = TorrentFile(
      name: name,
      length: clampedSize,
      bytesCompleted: min(clampedSize, max(0, completed))
    )
    let wanted = priority != 0
    let mappedPriority: Int
    if priority >= 6 {
      mappedPriority = TorrentFilePriority.high.rawValue
    } else if priority == 0 {
      mappedPriority = TorrentFilePriority.normal.rawValue
    } else {
      mappedPriority = TorrentFilePriority.normal.rawValue
    }
    let stat = TorrentFileStat(
      bytesCompleted: file.bytesCompleted,
      wanted: wanted,
      priority: mappedPriority
    )
    return (file, stat)
  }
}

/// Wire response from `GET /api/v2/torrents/properties`.
struct QBittorrentTorrentProperties: Decodable, Sendable {
  let savePath: String?
  let pieceSize: Int64?
  let piecesNum: Int?
  let isPrivate: Bool?

  enum CodingKeys: String, CodingKey {
    case savePath = "save_path"
    case pieceSize = "piece_size"
    case piecesNum = "pieces_num"
  }

  private enum PrivacyCodingKeys: String, CodingKey {
    case isPrivate
    case isPrivateSnake = "is_private"
    case isPrivateShort = "private"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    savePath = try c.decodeIfPresent(String.self, forKey: .savePath)
    pieceSize = try c.decodeIfPresent(Int64.self, forKey: .pieceSize)
    piecesNum = try c.decodeIfPresent(Int.self, forKey: .piecesNum)

    let p = try decoder.container(keyedBy: PrivacyCodingKeys.self)
    isPrivate =
      try p.decodeIfPresent(Bool.self, forKey: .isPrivate)
      ?? p.decodeIfPresent(Bool.self, forKey: .isPrivateSnake)
      ?? p.decodeIfPresent(Bool.self, forKey: .isPrivateShort)
  }
}

/// Wire response from `GET /api/v2/sync/torrentPeers`.
struct QBittorrentPeersResponse: Decodable, Sendable {
  struct PeerDTO: Decodable, Sendable {
    let ip: String?
    let port: Int?
    let client: String?
    let progress: Double?
    let dlSpeed: Int64?
    let upSpeed: Int64?
    let flags: String?
    let connection: String?

    enum CodingKeys: String, CodingKey {
      case ip
      case port
      case client
      case progress
      case dlSpeed = "dl_speed"
      case upSpeed = "up_speed"
      case flags
      case connection
    }

    /// Converts this peer DTO into a `TorrentPeer`.
    func toTorrentPeer() -> TorrentPeer {
      let flagString = flags ?? ""
      let connString = connection?.lowercased() ?? ""
      let isEncrypted = flagString.contains("E") || flagString.contains("e")
      let isUTP = connString.contains("utp") || flagString.contains("P")
      return TorrentPeer(
        address: ip ?? "",
        port: port ?? 0,
        clientName: (client?.isEmpty == false) ? (client ?? "Unknown") : "Unknown",
        progress: progress ?? 0,
        rateToClient: dlSpeed ?? 0,
        rateToPeer: upSpeed ?? 0,
        flagStr: flagString,
        isEncrypted: isEncrypted,
        isUTP: isUTP
      )
    }
  }

  let peers: [String: PeerDTO]?
}

/// Encodes qBittorrent `torrents/pieceStates` (`[Int]`) into `TorrentPieceMap` base64 bitfields.
public enum QBittorrentPieceStatesEncoder {
  /// Encodes piece states (`2` == downloaded) into a big-endian MSB-first base64 string.
  public static func encodeBase64Bitfield(from states: [Int]) -> String? {
    guard !states.isEmpty else { return nil }
    let byteCount = (states.count - 1) / 8 + 1
    var bytes = [UInt8](repeating: 0, count: byteCount)
    for (index, state) in states.enumerated() where state == 2 {
      let byteIndex = index / 8
      let mask = UInt8(1) << (7 - (index % 8))
      bytes[byteIndex] |= mask
    }
    return Data(bytes).base64EncodedString()
  }
}

/// Extracts infohash and optional display name from a `magnet:?` URI.
public enum MagnetLinkParser {
  /// Extracts `(infoHash, name)` from a magnet URI when `xt=urn:btih:...` is present.
  public static func parse(_ raw: String) -> (infoHash: String, name: String)? {
    parseIdentities(raw).map { ($0.infoHash, $0.name) }
  }

  static func parseIdentities(
    _ raw: String, useHashAsFallbackName: Bool = true
  ) -> (infoHash: String, name: String, hybridInfoHashV2: String?)? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("magnet:?"),
      let components = URLComponents(string: trimmed),
      let queryItems = components.queryItems
    else {
      return nil
    }

    var infoHash: String?
    var fallbackV2Hash: String?
    var displayName = ""

    for item in queryItems {
      if item.name.lowercased() == "xt", let value = item.value {
        let lower = value.lowercased()
        if lower.hasPrefix("urn:btih:") {
          let rawHash = String(value.dropFirst("urn:btih:".count))
          if rawHash.count == 40,
            rawHash.unicodeScalars.allSatisfy({
              ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F")
            })
          {
            infoHash = rawHash.lowercased()
          } else if rawHash.count == 32, let hex = decodeBase32ToHex(rawHash) {
            infoHash = hex
          }
        } else if lower.hasPrefix("urn:btmh:1220") {
          let rawHash = String(value.dropFirst("urn:btmh:1220".count))
          if rawHash.count == 64,
            rawHash.unicodeScalars.allSatisfy({
              ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F")
            })
          {
            fallbackV2Hash = rawHash.lowercased()
          }
        }
      } else if item.name.lowercased() == "dn", let value = item.value, !value.isEmpty {
        displayName = value
      }
    }

    guard let resolvedHash = infoHash ?? fallbackV2Hash else { return nil }
    return (
      resolvedHash, displayName.isEmpty && useHashAsFallbackName ? resolvedHash : displayName,
      infoHash == nil ? nil : fallbackV2Hash
    )
  }

  private static func decodeBase32ToHex(_ base32: String) -> String? {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    var lookup: [Character: UInt8] = [:]
    for (idx, char) in alphabet.enumerated() {
      lookup[char] = UInt8(idx)
    }

    var buffer: UInt32 = 0
    var bitsLeft = 0
    var bytes: [UInt8] = []
    bytes.reserveCapacity(20)

    for char in base32.uppercased() {
      guard let val = lookup[char] else { return nil }
      buffer = (buffer << 5) | UInt32(val)
      bitsLeft += 5
      if bitsLeft >= 8 {
        bitsLeft -= 8
        bytes.append(UInt8((buffer >> bitsLeft) & 0xFF))
      }
    }

    guard bytes.count == 20 else { return nil }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }
}
