import Foundation

/// Bucket identifier grouping torrents by normalized tracker host or unknown tracker.
public enum TrackerBucketID: Hashable, Sendable {
  /// Bucket for a specific normalized tracker host.
  case host(String)
  /// Bucket for torrents with no identifiable tracker host.
  case unknown
}

/// Aggregated upload, download, session, and active time totals.
public struct UsageSummaryMetrics: Equatable, Hashable, Sendable {
  /// Total uploaded bytes.
  public let uploadedBytes: Int64
  /// Total downloaded bytes.
  public let downloadedBytes: Int64
  /// Number of files or torrents added.
  public let filesAdded: Int
  /// Number of daemon sessions recorded.
  public let sessionCount: Int
  /// Active daemon runtime in seconds.
  public let secondsActive: Int64

  /// Creates a clamped usage summary metric snapshot.
  public init(
    uploadedBytes: Int64 = 0,
    downloadedBytes: Int64 = 0,
    filesAdded: Int = 0,
    sessionCount: Int = 0,
    secondsActive: Int64 = 0
  ) {
    self.uploadedBytes = max(0, uploadedBytes)
    self.downloadedBytes = max(0, downloadedBytes)
    self.filesAdded = max(0, filesAdded)
    self.sessionCount = max(0, sessionCount)
    self.secondsActive = max(0, secondsActive)
  }

  /// Creates usage summary metrics from raw Transmission daemon usage stats.
  public init(usageStats: UsageStats) {
    self.init(
      uploadedBytes: usageStats.uploadedBytes,
      downloadedBytes: usageStats.downloadedBytes,
      filesAdded: usageStats.filesAdded,
      sessionCount: usageStats.sessionCount,
      secondsActive: usageStats.secondsActive
    )
  }

  /// Weighted share ratio across uploaded and downloaded bytes.
  public var ratio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: uploadedBytes,
      downloadedBytes: downloadedBytes
    )
  }

  /// Net upload minus download buffer in bytes.
  public var netBufferBytes: Int64 {
    uploadedBytes - downloadedBytes
  }
}

/// Per-tracker seeding footprint, traffic, and activity statistics.
public struct TrackerSeedingStats: Identifiable, Equatable, Hashable, Sendable {
  /// Unique bucket identifier for the tracker.
  public let id: TrackerBucketID
  /// Normalized tracker host, or `nil` for unknown trackers.
  public let trackerHost: String?
  /// Localized display name for the tracker bucket.
  public let displayHost: String
  /// Number of torrents associated with this tracker.
  public let torrentCount: Int
  /// Number of actively transferring torrents on this tracker.
  public let activeTorrentCount: Int
  /// Number of seeding torrents on this tracker.
  public let seedingTorrentCount: Int
  /// Number of torrents reporting tracker announce errors.
  public let errorCount: Int
  /// Total completed bytes currently seeding for this tracker.
  public let seedingFootprintBytes: Int64
  /// Combined size of all loaded torrents for this tracker.
  public let totalSizeBytes: Int64
  /// Total uploaded bytes for this tracker.
  public let uploadedBytes: Int64
  /// Total downloaded bytes for this tracker.
  public let downloadedBytes: Int64
  /// Current live upload rate in bytes per second.
  public let uploadRateBytesPerSecond: Int64
  /// Current live download rate in bytes per second.
  public let downloadRateBytesPerSecond: Int64
  /// Fraction of total seeding footprint attributed to this tracker.
  public let seedingShare: Double
  /// Fraction of total loaded upload bytes attributed to this tracker.
  public let uploadShare: Double

  /// Creates a per-tracker seeding statistics row.
  public init(
    id: TrackerBucketID,
    trackerHost: String?,
    displayHost: String,
    torrentCount: Int,
    activeTorrentCount: Int,
    seedingTorrentCount: Int,
    errorCount: Int,
    seedingFootprintBytes: Int64,
    totalSizeBytes: Int64,
    uploadedBytes: Int64,
    downloadedBytes: Int64,
    uploadRateBytesPerSecond: Int64,
    downloadRateBytesPerSecond: Int64,
    seedingShare: Double,
    uploadShare: Double
  ) {
    self.id = id
    self.trackerHost = trackerHost
    self.displayHost = displayHost
    self.torrentCount = torrentCount
    self.activeTorrentCount = activeTorrentCount
    self.seedingTorrentCount = seedingTorrentCount
    self.errorCount = errorCount
    self.seedingFootprintBytes = seedingFootprintBytes
    self.totalSizeBytes = totalSizeBytes
    self.uploadedBytes = uploadedBytes
    self.downloadedBytes = downloadedBytes
    self.uploadRateBytesPerSecond = uploadRateBytesPerSecond
    self.downloadRateBytesPerSecond = downloadRateBytesPerSecond
    self.seedingShare = seedingShare
    self.uploadShare = uploadShare
  }

  /// Weighted upload-to-download ratio across all torrents in this bucket.
  public var weightedRatio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: uploadedBytes,
      downloadedBytes: downloadedBytes
    )
  }

  /// Returns `true` when this bucket aggregates torrents without a tracker host.
  public var isUnknownTracker: Bool {
    trackerHost == nil
  }
}

/// Sort columns supported in the per-tracker seeding analytics table.
public enum TrackerAnalyticsSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
  /// Sort by seeding footprint size.
  case seedingFootprint = "Seeding Size"
  /// Sort by cumulative uploaded bytes.
  case uploadedBytes = "Uploaded"
  /// Sort by live upload speed.
  case uploadSpeed = "Upload Speed"
  /// Sort by weighted share ratio.
  case weightedRatio = "Ratio"
  /// Sort by torrent count.
  case torrentCount = "Torrents"
  /// Sort alphabetically by tracker host.
  case tracker = "Tracker"

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display title for the sort option.
  public var localizedTitle: String {
    L10n.string(rawValue)
  }

  /// Whether ascending order is the natural default for this option.
  public var defaultAscending: Bool {
    self == .tracker
  }
}

/// Snapshot of overall and per-tracker seeding analytics computed from daemon state.
public struct SeedingAnalyticsSnapshot: Equatable, Hashable, Sendable {
  /// Daemon-reported cumulative session statistics, if available.
  public let cumulative: UsageSummaryMetrics?
  /// Daemon-reported current session statistics, if available.
  public let currentSession: UsageSummaryMetrics?
  /// Current live global upload speed in bytes per second.
  public let liveUploadSpeed: Int64
  /// Current live global download speed in bytes per second.
  public let liveDownloadSpeed: Int64
  /// Total loaded torrent count.
  public let totalTorrentCount: Int
  /// Number of actively transferring torrents.
  public let activeTorrentCount: Int
  /// Number of torrents in seeding states.
  public let seedingTorrentCount: Int
  /// Number of paused torrents.
  public let pausedTorrentCount: Int
  /// Total seeding footprint across seeding torrents in bytes.
  public let totalSeedingFootprintBytes: Int64
  /// Total effective size of all loaded torrents in bytes.
  public let totalLoadedSizeBytes: Int64
  /// Sum of uploaded bytes across loaded torrents.
  public let totalLoadedUploadedBytes: Int64
  /// Sum of downloaded bytes across loaded torrents.
  public let totalLoadedDownloadedBytes: Int64
  /// Per-tracker statistics rows sorted by default seeding footprint order.
  public let trackerBreakdown: [TrackerSeedingStats]

  /// Creates a seeding analytics snapshot.
  public init(
    cumulative: UsageSummaryMetrics?,
    currentSession: UsageSummaryMetrics?,
    liveUploadSpeed: Int64,
    liveDownloadSpeed: Int64,
    totalTorrentCount: Int,
    activeTorrentCount: Int,
    seedingTorrentCount: Int,
    pausedTorrentCount: Int,
    totalSeedingFootprintBytes: Int64,
    totalLoadedSizeBytes: Int64,
    totalLoadedUploadedBytes: Int64,
    totalLoadedDownloadedBytes: Int64,
    trackerBreakdown: [TrackerSeedingStats]
  ) {
    self.cumulative = cumulative
    self.currentSession = currentSession
    self.liveUploadSpeed = liveUploadSpeed
    self.liveDownloadSpeed = liveDownloadSpeed
    self.totalTorrentCount = totalTorrentCount
    self.activeTorrentCount = activeTorrentCount
    self.seedingTorrentCount = seedingTorrentCount
    self.pausedTorrentCount = pausedTorrentCount
    self.totalSeedingFootprintBytes = totalSeedingFootprintBytes
    self.totalLoadedSizeBytes = totalLoadedSizeBytes
    self.totalLoadedUploadedBytes = totalLoadedUploadedBytes
    self.totalLoadedDownloadedBytes = totalLoadedDownloadedBytes
    self.trackerBreakdown = trackerBreakdown
  }

  /// Weighted share ratio across all loaded torrents.
  public var loadedWeightedRatio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: totalLoadedUploadedBytes,
      downloadedBytes: totalLoadedDownloadedBytes
    )
  }

  /// Number of known tracker hosts present in the breakdown.
  public var knownTrackerCount: Int {
    trackerBreakdown.reduce(0) { $0 + ($1.isUnknownTracker ? 0 : 1) }
  }

  /// Returns `trackerBreakdown` sorted by the requested option and direction.
  public func sortedTrackerBreakdown(
    by option: TrackerAnalyticsSortOption,
    ascending: Bool
  ) -> [TrackerSeedingStats] {
    trackerBreakdown.sorted { lhs, rhs in
      let comparison = SeedingAnalyticsBuilder.compare(lhs, rhs, by: option)
      if comparison == .orderedSame {
        return SeedingAnalyticsBuilder.tieBreakOrder(lhs, rhs)
      }
      return ascending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
    }
  }
}

/// Per-tracker and loaded-torrent seeding aggregation independent of live session stats.
public struct TrackerSeedingAggregation: Equatable, Hashable, Sendable {
  /// Total loaded torrent count.
  public let totalTorrentCount: Int
  /// Number of actively transferring torrents.
  public let activeTorrentCount: Int
  /// Number of torrents in seeding states.
  public let seedingTorrentCount: Int
  /// Number of paused torrents.
  public let pausedTorrentCount: Int
  /// Total seeding footprint across seeding torrents in bytes.
  public let totalSeedingFootprintBytes: Int64
  /// Total effective size of all loaded torrents in bytes.
  public let totalLoadedSizeBytes: Int64
  /// Sum of uploaded bytes across loaded torrents.
  public let totalLoadedUploadedBytes: Int64
  /// Sum of downloaded bytes across loaded torrents.
  public let totalLoadedDownloadedBytes: Int64
  /// Sum of per-torrent upload rates used when daemon session stats are unavailable.
  public let fallbackUploadSpeed: Int64
  /// Sum of per-torrent download rates used when daemon session stats are unavailable.
  public let fallbackDownloadSpeed: Int64
  /// Per-tracker statistics rows sorted by default seeding footprint order.
  public let trackerBreakdown: [TrackerSeedingStats]
  /// Whether any counter saturated at `Int64.max` during aggregation.
  public let didSaturate: Bool

  /// Creates a torrent-level seeding aggregation snapshot.
  public init(
    totalTorrentCount: Int,
    activeTorrentCount: Int,
    seedingTorrentCount: Int,
    pausedTorrentCount: Int,
    totalSeedingFootprintBytes: Int64,
    totalLoadedSizeBytes: Int64,
    totalLoadedUploadedBytes: Int64,
    totalLoadedDownloadedBytes: Int64,
    fallbackUploadSpeed: Int64,
    fallbackDownloadSpeed: Int64,
    trackerBreakdown: [TrackerSeedingStats],
    didSaturate: Bool = false
  ) {
    self.totalTorrentCount = totalTorrentCount
    self.activeTorrentCount = activeTorrentCount
    self.seedingTorrentCount = seedingTorrentCount
    self.pausedTorrentCount = pausedTorrentCount
    self.totalSeedingFootprintBytes = totalSeedingFootprintBytes
    self.totalLoadedSizeBytes = totalLoadedSizeBytes
    self.totalLoadedUploadedBytes = totalLoadedUploadedBytes
    self.totalLoadedDownloadedBytes = totalLoadedDownloadedBytes
    self.fallbackUploadSpeed = fallbackUploadSpeed
    self.fallbackDownloadSpeed = fallbackDownloadSpeed
    self.trackerBreakdown = trackerBreakdown
    self.didSaturate = didSaturate
  }
}

/// Computes `SeedingAnalyticsSnapshot` aggregations and tracker comparisons.
public enum SeedingAnalyticsBuilder {
  private struct Contribution {
    let bucketID: TrackerBucketID
    let trackerHost: String?
    let isActive: Bool
    let isSeeding: Bool
    let isPaused: Bool
    let hasError: Bool
    let seedingBytes: Int64
    let effectiveBytes: Int64
    let uploaded: Int64
    let downloaded: Int64
    let upRate: Int64
    let downRate: Int64

    init(torrent: Torrent) {
      let host = torrent.primaryTrackerHost
      if let host, !host.isEmpty {
        self.bucketID = .host(host)
        self.trackerHost = host
      } else {
        self.bucketID = .unknown
        self.trackerHost = nil
      }
      let active = torrent.isActive
      let seeding = torrent.status.isSeedingGroup
      self.isActive = active
      self.isSeeding = seeding
      self.isPaused = torrent.status.isPaused
      self.hasError = torrent.hasTrackerAnnounceError
      self.seedingBytes = seeding ? max(0, torrent.completedBytes) : 0
      self.effectiveBytes = max(0, torrent.effectiveTotalBytes)
      self.uploaded = max(0, torrent.uploadedEver)
      self.downloaded = max(0, torrent.downloadedEver)
      self.upRate = max(0, torrent.rateUpload)
      self.downRate = max(0, torrent.rateDownload)
    }
  }

  private struct MutableBucket {
    let id: TrackerBucketID
    let trackerHost: String?
    let displayHost: String
    var torrentCount: Int = 0
    var activeTorrentCount: Int = 0
    var seedingTorrentCount: Int = 0
    var errorCount: Int = 0
    var seedingFootprintBytes: Int64 = 0
    var totalSizeBytes: Int64 = 0
    var uploadedBytes: Int64 = 0
    var downloadedBytes: Int64 = 0
    var uploadRateBytesPerSecond: Int64 = 0
    var downloadRateBytesPerSecond: Int64 = 0

    init(id: TrackerBucketID, trackerHost: String?, displayHost: String? = nil) {
      self.id = id
      self.trackerHost = trackerHost
      self.displayHost = displayHost ?? trackerHost ?? L10n.string("No Tracker")
    }

    init(stats: TrackerSeedingStats) {
      self.id = stats.id
      self.trackerHost = stats.trackerHost
      self.displayHost = stats.displayHost
      self.torrentCount = stats.torrentCount
      self.activeTorrentCount = stats.activeTorrentCount
      self.seedingTorrentCount = stats.seedingTorrentCount
      self.errorCount = stats.errorCount
      self.seedingFootprintBytes = stats.seedingFootprintBytes
      self.totalSizeBytes = stats.totalSizeBytes
      self.uploadedBytes = stats.uploadedBytes
      self.downloadedBytes = stats.downloadedBytes
      self.uploadRateBytesPerSecond = stats.uploadRateBytesPerSecond
      self.downloadRateBytesPerSecond = stats.downloadRateBytesPerSecond
    }

    mutating func add(_ c: Contribution, didSaturate: inout Bool) {
      torrentCount += 1
      if c.isActive { activeTorrentCount += 1 }
      if c.isSeeding { seedingTorrentCount += 1 }
      if c.hasError { errorCount += 1 }
      seedingFootprintBytes = addCheckingSaturation(
        seedingFootprintBytes,
        c.seedingBytes,
        didSaturate: &didSaturate
      )
      totalSizeBytes = addCheckingSaturation(
        totalSizeBytes,
        c.effectiveBytes,
        didSaturate: &didSaturate
      )
      uploadedBytes = addCheckingSaturation(uploadedBytes, c.uploaded, didSaturate: &didSaturate)
      downloadedBytes = addCheckingSaturation(
        downloadedBytes,
        c.downloaded,
        didSaturate: &didSaturate
      )
      uploadRateBytesPerSecond = addCheckingSaturation(
        uploadRateBytesPerSecond,
        c.upRate,
        didSaturate: &didSaturate
      )
      downloadRateBytesPerSecond = addCheckingSaturation(
        downloadRateBytesPerSecond,
        c.downRate,
        didSaturate: &didSaturate
      )
    }

    mutating func addExact(_ c: Contribution) -> Bool {
      torrentCount += 1
      if c.isActive { activeTorrentCount += 1 }
      if c.isSeeding { seedingTorrentCount += 1 }
      if c.hasError { errorCount += 1 }
      guard
        let nextSeeding = checkedAdd(seedingFootprintBytes, c.seedingBytes),
        let nextSize = checkedAdd(totalSizeBytes, c.effectiveBytes),
        let nextUploaded = checkedAdd(uploadedBytes, c.uploaded),
        let nextDownloaded = checkedAdd(downloadedBytes, c.downloaded),
        let nextUpRate = checkedAdd(uploadRateBytesPerSecond, c.upRate),
        let nextDownRate = checkedAdd(downloadRateBytesPerSecond, c.downRate)
      else {
        return false
      }
      seedingFootprintBytes = nextSeeding
      totalSizeBytes = nextSize
      uploadedBytes = nextUploaded
      downloadedBytes = nextDownloaded
      uploadRateBytesPerSecond = nextUpRate
      downloadRateBytesPerSecond = nextDownRate
      return true
    }

    mutating func subtractExact(_ c: Contribution) -> Bool {
      torrentCount -= 1
      if c.isActive { activeTorrentCount -= 1 }
      if c.isSeeding { seedingTorrentCount -= 1 }
      if c.hasError { errorCount -= 1 }
      guard torrentCount >= 0,
        activeTorrentCount >= 0,
        seedingTorrentCount >= 0,
        errorCount >= 0,
        let nextSeeding = checkedSubtract(seedingFootprintBytes, c.seedingBytes),
        let nextSize = checkedSubtract(totalSizeBytes, c.effectiveBytes),
        let nextUploaded = checkedSubtract(uploadedBytes, c.uploaded),
        let nextDownloaded = checkedSubtract(downloadedBytes, c.downloaded),
        let nextUpRate = checkedSubtract(uploadRateBytesPerSecond, c.upRate),
        let nextDownRate = checkedSubtract(downloadRateBytesPerSecond, c.downRate)
      else {
        return false
      }
      seedingFootprintBytes = nextSeeding
      totalSizeBytes = nextSize
      uploadedBytes = nextUploaded
      downloadedBytes = nextDownloaded
      uploadRateBytesPerSecond = nextUpRate
      downloadRateBytesPerSecond = nextDownRate
      return true
    }
  }

  private static func addCheckingSaturation(
    _ lhs: Int64,
    _ rhs: Int64,
    didSaturate: inout Bool
  ) -> Int64 {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    guard overflow else { return result }
    didSaturate = true
    return (lhs >= 0 && rhs >= 0) ? Int64.max : Int64.min
  }

  private static func checkedAdd(_ lhs: Int64, _ rhs: Int64) -> Int64? {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    guard !overflow, result >= 0 else { return nil }
    return result
  }

  private static func checkedSubtract(_ lhs: Int64, _ rhs: Int64) -> Int64? {
    let (result, overflow) = lhs.subtractingReportingOverflow(rhs)
    guard !overflow, result >= 0 else { return nil }
    return result
  }

  /// Adds two `Int64` values with saturation on signed overflow.
  public static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    guard overflow else { return result }
    return (lhs >= 0 && rhs >= 0) ? Int64.max : Int64.min
  }

  /// Computes a Transmission-compatible weighted ratio (`-1` for none, `-2` for infinite).
  public static func weightedRatio(uploadedBytes: Int64, downloadedBytes: Int64) -> Double {
    let uploaded = max(0, uploadedBytes)
    let downloaded = max(0, downloadedBytes)
    if downloaded > 0 {
      return Double(uploaded) / Double(downloaded)
    }
    if uploaded > 0 {
      return -2.0
    }
    return -1.0
  }

  /// Returns whether two torrent snapshots contribute identically to tracker aggregation.
  public static func aggregationContributionMatches(_ lhs: Torrent, _ rhs: Torrent) -> Bool {
    lhs.isActive == rhs.isActive
      && lhs.status.isSeedingGroup == rhs.status.isSeedingGroup
      && lhs.status.isPaused == rhs.status.isPaused
      && lhs.hasTrackerAnnounceError == rhs.hasTrackerAnnounceError
      && (!lhs.status.isSeedingGroup || max(0, lhs.completedBytes) == max(0, rhs.completedBytes))
      && max(0, lhs.effectiveTotalBytes) == max(0, rhs.effectiveTotalBytes)
      && max(0, lhs.uploadedEver) == max(0, rhs.uploadedEver)
      && max(0, lhs.downloadedEver) == max(0, rhs.downloadedEver)
      && max(0, lhs.rateUpload) == max(0, rhs.rateUpload)
      && max(0, lhs.rateDownload) == max(0, rhs.rateDownload)
      && lhs.primaryTrackerHost == rhs.primaryTrackerHost
  }

  /// Aggregates per-tracker and loaded-torrent seeding metrics without reading session stats.
  public static func buildAggregation(torrents: [Torrent]) -> TrackerSeedingAggregation {
    var bucketsByID: [TrackerBucketID: MutableBucket] = [:]
    var activeCount = 0
    var seedingCount = 0
    var pausedCount = 0
    var totalSeedingFootprint: Int64 = 0
    var totalLoadedSize: Int64 = 0
    var totalLoadedUploaded: Int64 = 0
    var totalLoadedDownloaded: Int64 = 0
    var fallbackUploadSpeed: Int64 = 0
    var fallbackDownloadSpeed: Int64 = 0
    var didSaturate = false

    for torrent in torrents {
      let contribution = Contribution(torrent: torrent)
      if contribution.isActive { activeCount += 1 }
      if contribution.isSeeding { seedingCount += 1 }
      if contribution.isPaused { pausedCount += 1 }

      totalSeedingFootprint = addCheckingSaturation(
        totalSeedingFootprint,
        contribution.seedingBytes,
        didSaturate: &didSaturate
      )
      totalLoadedSize = addCheckingSaturation(
        totalLoadedSize,
        contribution.effectiveBytes,
        didSaturate: &didSaturate
      )
      totalLoadedUploaded = addCheckingSaturation(
        totalLoadedUploaded,
        contribution.uploaded,
        didSaturate: &didSaturate
      )
      totalLoadedDownloaded = addCheckingSaturation(
        totalLoadedDownloaded,
        contribution.downloaded,
        didSaturate: &didSaturate
      )
      fallbackUploadSpeed = addCheckingSaturation(
        fallbackUploadSpeed,
        contribution.upRate,
        didSaturate: &didSaturate
      )
      fallbackDownloadSpeed = addCheckingSaturation(
        fallbackDownloadSpeed,
        contribution.downRate,
        didSaturate: &didSaturate
      )

      var bucket =
        bucketsByID[contribution.bucketID]
        ?? MutableBucket(id: contribution.bucketID, trackerHost: contribution.trackerHost)
      bucket.add(contribution, didSaturate: &didSaturate)
      bucketsByID[contribution.bucketID] = bucket
    }

    let breakdown = makeSortedBreakdown(
      bucketsByID: bucketsByID,
      totalSeedingFootprint: totalSeedingFootprint,
      totalLoadedUploaded: totalLoadedUploaded
    )

    return TrackerSeedingAggregation(
      totalTorrentCount: torrents.count,
      activeTorrentCount: activeCount,
      seedingTorrentCount: seedingCount,
      pausedTorrentCount: pausedCount,
      totalSeedingFootprintBytes: totalSeedingFootprint,
      totalLoadedSizeBytes: totalLoadedSize,
      totalLoadedUploadedBytes: totalLoadedUploaded,
      totalLoadedDownloadedBytes: totalLoadedDownloaded,
      fallbackUploadSpeed: fallbackUploadSpeed,
      fallbackDownloadSpeed: fallbackDownloadSpeed,
      trackerBreakdown: breakdown,
      didSaturate: didSaturate
    )
  }

  /// Incrementally updates `aggregation` for changed and removed torrents.
  ///
  /// Returns `nil` if an exact update is not possible (for example after saturation or overflow),
  /// signaling the caller to fall back to `buildAggregation(torrents:)`.
  public static func updating(
    aggregation: TrackerSeedingAggregation,
    deltas: [(previous: Torrent, current: Torrent)],
    removed: [Torrent]
  ) -> TrackerSeedingAggregation? {
    guard !aggregation.didSaturate else { return nil }

    var totalTorrentCount = aggregation.totalTorrentCount
    var activeCount = aggregation.activeTorrentCount
    var seedingCount = aggregation.seedingTorrentCount
    var pausedCount = aggregation.pausedTorrentCount
    var totalSeedingFootprint = aggregation.totalSeedingFootprintBytes
    var totalLoadedSize = aggregation.totalLoadedSizeBytes
    var totalLoadedUploaded = aggregation.totalLoadedUploadedBytes
    var totalLoadedDownloaded = aggregation.totalLoadedDownloadedBytes
    var fallbackUploadSpeed = aggregation.fallbackUploadSpeed
    var fallbackDownloadSpeed = aggregation.fallbackDownloadSpeed

    var bucketsByID: [TrackerBucketID: MutableBucket] = [:]
    bucketsByID.reserveCapacity(aggregation.trackerBreakdown.count + 2)
    for row in aggregation.trackerBreakdown {
      bucketsByID[row.id] = MutableBucket(stats: row)
    }

    func subtractGlobal(_ c: Contribution) -> Bool {
      if c.isActive { activeCount -= 1 }
      if c.isSeeding { seedingCount -= 1 }
      if c.isPaused { pausedCount -= 1 }
      guard activeCount >= 0,
        seedingCount >= 0,
        pausedCount >= 0,
        let nextSeeding = checkedSubtract(totalSeedingFootprint, c.seedingBytes),
        let nextSize = checkedSubtract(totalLoadedSize, c.effectiveBytes),
        let nextUploaded = checkedSubtract(totalLoadedUploaded, c.uploaded),
        let nextDownloaded = checkedSubtract(totalLoadedDownloaded, c.downloaded),
        let nextUpRate = checkedSubtract(fallbackUploadSpeed, c.upRate),
        let nextDownRate = checkedSubtract(fallbackDownloadSpeed, c.downRate)
      else {
        return false
      }
      totalSeedingFootprint = nextSeeding
      totalLoadedSize = nextSize
      totalLoadedUploaded = nextUploaded
      totalLoadedDownloaded = nextDownloaded
      fallbackUploadSpeed = nextUpRate
      fallbackDownloadSpeed = nextDownRate
      return true
    }

    func addGlobal(_ c: Contribution) -> Bool {
      if c.isActive { activeCount += 1 }
      if c.isSeeding { seedingCount += 1 }
      if c.isPaused { pausedCount += 1 }
      guard let nextSeeding = checkedAdd(totalSeedingFootprint, c.seedingBytes),
        let nextSize = checkedAdd(totalLoadedSize, c.effectiveBytes),
        let nextUploaded = checkedAdd(totalLoadedUploaded, c.uploaded),
        let nextDownloaded = checkedAdd(totalLoadedDownloaded, c.downloaded),
        let nextUpRate = checkedAdd(fallbackUploadSpeed, c.upRate),
        let nextDownRate = checkedAdd(fallbackDownloadSpeed, c.downRate)
      else {
        return false
      }
      totalSeedingFootprint = nextSeeding
      totalLoadedSize = nextSize
      totalLoadedUploaded = nextUploaded
      totalLoadedDownloaded = nextDownloaded
      fallbackUploadSpeed = nextUpRate
      fallbackDownloadSpeed = nextDownRate
      return true
    }

    for torrent in removed {
      let oldContribution = Contribution(torrent: torrent)
      totalTorrentCount -= 1
      guard totalTorrentCount >= 0, subtractGlobal(oldContribution) else { return nil }
      guard var bucket = bucketsByID[oldContribution.bucketID],
        bucket.subtractExact(oldContribution)
      else {
        return nil
      }
      if bucket.torrentCount == 0 {
        bucketsByID.removeValue(forKey: oldContribution.bucketID)
      } else {
        bucketsByID[oldContribution.bucketID] = bucket
      }
    }

    for pair in deltas {
      let oldContribution = Contribution(torrent: pair.previous)
      let newContribution = Contribution(torrent: pair.current)

      guard subtractGlobal(oldContribution), addGlobal(newContribution) else { return nil }

      guard var oldBucket = bucketsByID[oldContribution.bucketID],
        oldBucket.subtractExact(oldContribution)
      else {
        return nil
      }
      if oldBucket.torrentCount == 0 {
        bucketsByID.removeValue(forKey: oldContribution.bucketID)
      } else {
        bucketsByID[oldContribution.bucketID] = oldBucket
      }

      var newBucket =
        bucketsByID[newContribution.bucketID]
        ?? MutableBucket(id: newContribution.bucketID, trackerHost: newContribution.trackerHost)
      guard newBucket.addExact(newContribution) else { return nil }
      bucketsByID[newContribution.bucketID] = newBucket
    }

    let breakdown = makeSortedBreakdown(
      bucketsByID: bucketsByID,
      totalSeedingFootprint: totalSeedingFootprint,
      totalLoadedUploaded: totalLoadedUploaded
    )

    return TrackerSeedingAggregation(
      totalTorrentCount: totalTorrentCount,
      activeTorrentCount: activeCount,
      seedingTorrentCount: seedingCount,
      pausedTorrentCount: pausedCount,
      totalSeedingFootprintBytes: totalSeedingFootprint,
      totalLoadedSizeBytes: totalLoadedSize,
      totalLoadedUploadedBytes: totalLoadedUploaded,
      totalLoadedDownloadedBytes: totalLoadedDownloaded,
      fallbackUploadSpeed: fallbackUploadSpeed,
      fallbackDownloadSpeed: fallbackDownloadSpeed,
      trackerBreakdown: breakdown,
      didSaturate: false
    )
  }

  /// Combines live daemon `sessionStats` with a precomputed `aggregation` in O(1).
  public static func snapshot(
    sessionStats: SessionStats?,
    aggregation: TrackerSeedingAggregation
  ) -> SeedingAnalyticsSnapshot {
    let liveUpload = max(0, sessionStats?.uploadSpeed ?? aggregation.fallbackUploadSpeed)
    let liveDownload = max(0, sessionStats?.downloadSpeed ?? aggregation.fallbackDownloadSpeed)

    return SeedingAnalyticsSnapshot(
      cumulative: sessionStats.map { UsageSummaryMetrics(usageStats: $0.cumulativeStats) },
      currentSession: sessionStats.map { UsageSummaryMetrics(usageStats: $0.currentStats) },
      liveUploadSpeed: liveUpload,
      liveDownloadSpeed: liveDownload,
      totalTorrentCount: aggregation.totalTorrentCount,
      activeTorrentCount: aggregation.activeTorrentCount,
      seedingTorrentCount: aggregation.seedingTorrentCount,
      pausedTorrentCount: aggregation.pausedTorrentCount,
      totalSeedingFootprintBytes: aggregation.totalSeedingFootprintBytes,
      totalLoadedSizeBytes: aggregation.totalLoadedSizeBytes,
      totalLoadedUploadedBytes: aggregation.totalLoadedUploadedBytes,
      totalLoadedDownloadedBytes: aggregation.totalLoadedDownloadedBytes,
      trackerBreakdown: aggregation.trackerBreakdown
    )
  }

  /// Aggregates global and per-tracker seeding metrics from session stats and loaded torrents.
  public static func build(
    sessionStats: SessionStats?,
    torrents: [Torrent]
  ) -> SeedingAnalyticsSnapshot {
    snapshot(sessionStats: sessionStats, aggregation: buildAggregation(torrents: torrents))
  }

  private static func makeSortedBreakdown(
    bucketsByID: [TrackerBucketID: MutableBucket],
    totalSeedingFootprint: Int64,
    totalLoadedUploaded: Int64
  ) -> [TrackerSeedingStats] {
    bucketsByID.values.map { bucket in
      let seedingShare: Double =
        totalSeedingFootprint > 0
        ? Double(bucket.seedingFootprintBytes) / Double(totalSeedingFootprint)
        : 0
      let uploadShare: Double =
        totalLoadedUploaded > 0
        ? Double(bucket.uploadedBytes) / Double(totalLoadedUploaded)
        : 0

      return TrackerSeedingStats(
        id: bucket.id,
        trackerHost: bucket.trackerHost,
        displayHost: bucket.displayHost,
        torrentCount: bucket.torrentCount,
        activeTorrentCount: bucket.activeTorrentCount,
        seedingTorrentCount: bucket.seedingTorrentCount,
        errorCount: bucket.errorCount,
        seedingFootprintBytes: bucket.seedingFootprintBytes,
        totalSizeBytes: bucket.totalSizeBytes,
        uploadedBytes: bucket.uploadedBytes,
        downloadedBytes: bucket.downloadedBytes,
        uploadRateBytesPerSecond: bucket.uploadRateBytesPerSecond,
        downloadRateBytesPerSecond: bucket.downloadRateBytesPerSecond,
        seedingShare: seedingShare,
        uploadShare: uploadShare
      )
    }
    .sorted { lhs, rhs in
      defaultSortOrder(lhs, rhs)
    }
  }

  private static func defaultSortOrder(
    _ lhs: TrackerSeedingStats,
    _ rhs: TrackerSeedingStats
  ) -> Bool {
    if lhs.seedingFootprintBytes != rhs.seedingFootprintBytes {
      return lhs.seedingFootprintBytes > rhs.seedingFootprintBytes
    }
    return tieBreakOrder(lhs, rhs)
  }

  /// Deterministic tie-breaker comparing two tracker analytics rows.
  public static func tieBreakOrder(
    _ lhs: TrackerSeedingStats,
    _ rhs: TrackerSeedingStats
  ) -> Bool {
    if lhs.uploadedBytes != rhs.uploadedBytes {
      return lhs.uploadedBytes > rhs.uploadedBytes
    }
    if lhs.isUnknownTracker != rhs.isUnknownTracker {
      return !lhs.isUnknownTracker
    }
    return lhs.displayHost.localizedCaseInsensitiveCompare(rhs.displayHost) == .orderedAscending
  }

  /// Compares two tracker analytics rows using the specified sort option.
  public static func compare(
    _ lhs: TrackerSeedingStats,
    _ rhs: TrackerSeedingStats,
    by option: TrackerAnalyticsSortOption
  ) -> ComparisonResult {
    switch option {
    case .seedingFootprint:
      return compareComparable(lhs.seedingFootprintBytes, rhs.seedingFootprintBytes)
    case .uploadedBytes:
      return compareComparable(lhs.uploadedBytes, rhs.uploadedBytes)
    case .uploadSpeed:
      return compareComparable(lhs.uploadRateBytesPerSecond, rhs.uploadRateBytesPerSecond)
    case .weightedRatio:
      return compareRatio(lhs.weightedRatio, rhs.weightedRatio)
    case .torrentCount:
      return compareComparable(lhs.torrentCount, rhs.torrentCount)
    case .tracker:
      if lhs.isUnknownTracker != rhs.isUnknownTracker {
        return lhs.isUnknownTracker ? .orderedDescending : .orderedAscending
      }
      return lhs.displayHost.localizedCaseInsensitiveCompare(rhs.displayHost)
    }
  }

  private static func compareComparable<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
    if lhs < rhs { return .orderedAscending }
    if lhs > rhs { return .orderedDescending }
    return .orderedSame
  }

  private static func ratioSortRank(_ ratio: Double) -> (tier: Int, value: Double) {
    if ratio == -2.0 || ratio.isInfinite {
      return (tier: 2, value: 0)
    }
    if ratio < 0 || ratio.isNaN {
      return (tier: 0, value: 0)
    }
    return (tier: 1, value: ratio)
  }

  private static func compareRatio(_ lhs: Double, _ rhs: Double) -> ComparisonResult {
    let leftRank = ratioSortRank(lhs)
    let rightRank = ratioSortRank(rhs)
    if leftRank.tier != rightRank.tier {
      return compareComparable(leftRank.tier, rightRank.tier)
    }
    return compareComparable(leftRank.value, rightRank.value)
  }
}
