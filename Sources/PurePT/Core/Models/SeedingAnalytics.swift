import Foundation

enum TrackerBucketID: Hashable, Sendable {
  case host(String)
  case unknown
}

struct UsageSummaryMetrics: Equatable, Hashable, Sendable {
  let uploadedBytes: Int64
  let downloadedBytes: Int64
  let filesAdded: Int
  let sessionCount: Int
  let secondsActive: Int64

  init(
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

  init(usageStats: UsageStats) {
    self.init(
      uploadedBytes: usageStats.uploadedBytes,
      downloadedBytes: usageStats.downloadedBytes,
      filesAdded: usageStats.filesAdded,
      sessionCount: usageStats.sessionCount,
      secondsActive: usageStats.secondsActive
    )
  }

  var ratio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: uploadedBytes,
      downloadedBytes: downloadedBytes
    )
  }

  var netBufferBytes: Int64 {
    uploadedBytes - downloadedBytes
  }
}

struct TrackerSeedingStats: Identifiable, Equatable, Hashable, Sendable {
  let id: TrackerBucketID
  let trackerHost: String?
  let displayHost: String
  let torrentCount: Int
  let activeTorrentCount: Int
  let seedingTorrentCount: Int
  let errorCount: Int
  let seedingFootprintBytes: Int64
  let totalSizeBytes: Int64
  let uploadedBytes: Int64
  let downloadedBytes: Int64
  let uploadRateBytesPerSecond: Int64
  let downloadRateBytesPerSecond: Int64
  let seedingShare: Double
  let uploadShare: Double

  var weightedRatio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: uploadedBytes,
      downloadedBytes: downloadedBytes
    )
  }

  var isUnknownTracker: Bool {
    trackerHost == nil
  }
}

enum TrackerAnalyticsSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
  case seedingFootprint = "Seeding Size"
  case uploadedBytes = "Uploaded"
  case uploadSpeed = "Upload Speed"
  case weightedRatio = "Ratio"
  case torrentCount = "Torrents"
  case tracker = "Tracker"

  var id: String { rawValue }

  var localizedTitle: String {
    L10n.string(rawValue)
  }

  var defaultAscending: Bool {
    self == .tracker
  }
}

struct SeedingAnalyticsSnapshot: Equatable, Hashable, Sendable {
  let cumulative: UsageSummaryMetrics?
  let currentSession: UsageSummaryMetrics?
  let liveUploadSpeed: Int64
  let liveDownloadSpeed: Int64
  let totalTorrentCount: Int
  let activeTorrentCount: Int
  let seedingTorrentCount: Int
  let pausedTorrentCount: Int
  let totalSeedingFootprintBytes: Int64
  let totalLoadedSizeBytes: Int64
  let totalLoadedUploadedBytes: Int64
  let totalLoadedDownloadedBytes: Int64
  let trackerBreakdown: [TrackerSeedingStats]

  var loadedWeightedRatio: Double {
    SeedingAnalyticsBuilder.weightedRatio(
      uploadedBytes: totalLoadedUploadedBytes,
      downloadedBytes: totalLoadedDownloadedBytes
    )
  }

  var knownTrackerCount: Int {
    trackerBreakdown.reduce(0) { $0 + ($1.isUnknownTracker ? 0 : 1) }
  }

  func sortedTrackerBreakdown(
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

enum SeedingAnalyticsBuilder {
  private struct MutableBucket {
    let id: TrackerBucketID
    let trackerHost: String?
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

    var displayHost: String {
      trackerHost ?? L10n.string("No Tracker")
    }
  }

  static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let (result, overflow) = lhs.addingReportingOverflow(rhs)
    guard overflow else { return result }
    return (lhs >= 0 && rhs >= 0) ? Int64.max : Int64.min
  }

  static func weightedRatio(uploadedBytes: Int64, downloadedBytes: Int64) -> Double {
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

  static func build(sessionStats: SessionStats?, torrents: [Torrent]) -> SeedingAnalyticsSnapshot {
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

    for torrent in torrents {
      let isActive = torrent.isActive
      let isSeeding = torrent.status.isSeedingGroup
      let isPaused = torrent.status.isPaused
      let hasError = torrent.hasTrackerAnnounceError

      let seedingBytes: Int64 = isSeeding ? max(0, torrent.completedBytes) : 0
      let effectiveBytes = max(0, torrent.effectiveTotalBytes)
      let uploaded = max(0, torrent.uploadedEver)
      let downloaded = max(0, torrent.downloadedEver)
      let upRate = max(0, torrent.rateUpload)
      let downRate = max(0, torrent.rateDownload)

      if isActive { activeCount += 1 }
      if isSeeding { seedingCount += 1 }
      if isPaused { pausedCount += 1 }

      totalSeedingFootprint = saturatingAdd(totalSeedingFootprint, seedingBytes)
      totalLoadedSize = saturatingAdd(totalLoadedSize, effectiveBytes)
      totalLoadedUploaded = saturatingAdd(totalLoadedUploaded, uploaded)
      totalLoadedDownloaded = saturatingAdd(totalLoadedDownloaded, downloaded)
      fallbackUploadSpeed = saturatingAdd(fallbackUploadSpeed, upRate)
      fallbackDownloadSpeed = saturatingAdd(fallbackDownloadSpeed, downRate)

      let normalizedHost =
        torrent.primaryTrackerHost.map { TrackerHitAndRunOverride.normalizeHost($0) } ?? ""
      let bucketID: TrackerBucketID = normalizedHost.isEmpty ? .unknown : .host(normalizedHost)
      let resolvedHost: String? = normalizedHost.isEmpty ? nil : normalizedHost

      var bucket =
        bucketsByID[bucketID] ?? MutableBucket(id: bucketID, trackerHost: resolvedHost)
      bucket.torrentCount += 1
      if isActive { bucket.activeTorrentCount += 1 }
      if isSeeding { bucket.seedingTorrentCount += 1 }
      if hasError { bucket.errorCount += 1 }
      bucket.seedingFootprintBytes = saturatingAdd(bucket.seedingFootprintBytes, seedingBytes)
      bucket.totalSizeBytes = saturatingAdd(bucket.totalSizeBytes, effectiveBytes)
      bucket.uploadedBytes = saturatingAdd(bucket.uploadedBytes, uploaded)
      bucket.downloadedBytes = saturatingAdd(bucket.downloadedBytes, downloaded)
      bucket.uploadRateBytesPerSecond = saturatingAdd(bucket.uploadRateBytesPerSecond, upRate)
      bucket.downloadRateBytesPerSecond = saturatingAdd(
        bucket.downloadRateBytesPerSecond,
        downRate
      )
      bucketsByID[bucketID] = bucket
    }

    let breakdown: [TrackerSeedingStats] = bucketsByID.values.map { bucket in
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

    let liveUpload = max(0, sessionStats?.uploadSpeed ?? fallbackUploadSpeed)
    let liveDownload = max(0, sessionStats?.downloadSpeed ?? fallbackDownloadSpeed)

    return SeedingAnalyticsSnapshot(
      cumulative: sessionStats.map { UsageSummaryMetrics(usageStats: $0.cumulativeStats) },
      currentSession: sessionStats.map { UsageSummaryMetrics(usageStats: $0.currentStats) },
      liveUploadSpeed: liveUpload,
      liveDownloadSpeed: liveDownload,
      totalTorrentCount: torrents.count,
      activeTorrentCount: activeCount,
      seedingTorrentCount: seedingCount,
      pausedTorrentCount: pausedCount,
      totalSeedingFootprintBytes: totalSeedingFootprint,
      totalLoadedSizeBytes: totalLoadedSize,
      totalLoadedUploadedBytes: totalLoadedUploaded,
      totalLoadedDownloadedBytes: totalLoadedDownloaded,
      trackerBreakdown: breakdown
    )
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

  static func tieBreakOrder(_ lhs: TrackerSeedingStats, _ rhs: TrackerSeedingStats) -> Bool {
    if lhs.uploadedBytes != rhs.uploadedBytes {
      return lhs.uploadedBytes > rhs.uploadedBytes
    }
    if lhs.isUnknownTracker != rhs.isUnknownTracker {
      return !lhs.isUnknownTracker
    }
    return lhs.displayHost.localizedCaseInsensitiveCompare(rhs.displayHost) == .orderedAscending
  }

  static func compare(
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
