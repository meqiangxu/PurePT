import Foundation

/// Time horizon options for transfer history charts.
public enum TransferHistoryTimeRange: String, CaseIterable, Identifiable, Sendable {
  /// Last 24 hours (hourly buckets).
  case day24h = "24h"
  /// Last 7 days (daily buckets).
  case week7d = "7d"
  /// Last 30 days (daily buckets).
  case month30d = "30d"
  /// Full retained daily history.
  case allTime = "All Time"

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display label for the range.
  public var localizedTitle: String {
    L10n.string(rawValue)
  }
}

/// Chart metric mode for transfer history visualizations.
public enum TransferHistoryChartMetric: String, CaseIterable, Identifiable, Sendable {
  /// Upload and download traffic deltas per bucket.
  case transferDelta = "Upload & Download"
  /// Cumulative weighted share ratio over time.
  case weightedRatio = "Ratio Trend"

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Localized display label for the chart metric.
  public var localizedTitle: String {
    L10n.string(rawValue)
  }
}

/// Per-tracker byte and torrent metrics stored inside a transfer history bucket.
public struct TrackerHistorySnapshot: Codable, Equatable, Hashable, Sendable {
  /// Normalized tracker host, or `nil` for unknown trackers.
  public let trackerHost: String?
  /// Total uploaded bytes attributed to this tracker.
  public let uploadedBytes: Int64
  /// Total downloaded bytes attributed to this tracker.
  public let downloadedBytes: Int64
  /// Total seeding footprint in bytes.
  public let seedingFootprintBytes: Int64
  /// Number of torrents in this tracker bucket.
  public let torrentCount: Int

  /// Creates a sanitized tracker history snapshot.
  public init(
    trackerHost: String?,
    uploadedBytes: Int64,
    downloadedBytes: Int64,
    seedingFootprintBytes: Int64,
    torrentCount: Int
  ) {
    if let rawHost = trackerHost {
      let normalized = TrackerHitAndRunOverride.normalizeHost(rawHost)
      self.trackerHost = normalized.isEmpty ? nil : normalized
    } else {
      self.trackerHost = nil
    }
    self.uploadedBytes = max(0, uploadedBytes)
    self.downloadedBytes = max(0, downloadedBytes)
    self.seedingFootprintBytes = max(0, seedingFootprintBytes)
    self.torrentCount = max(0, torrentCount)
  }

  /// Decodes a tracker history snapshot while sanitizing host and numeric bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawHost = try container.decodeIfPresent(String.self, forKey: .trackerHost)
    let uploaded = try container.decodeIfPresent(Int64.self, forKey: .uploadedBytes) ?? 0
    let downloaded = try container.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
    let footprint =
      try container.decodeIfPresent(Int64.self, forKey: .seedingFootprintBytes) ?? 0
    let count = try container.decodeIfPresent(Int.self, forKey: .torrentCount) ?? 0
    self.init(
      trackerHost: rawHost,
      uploadedBytes: uploaded,
      downloadedBytes: downloaded,
      seedingFootprintBytes: footprint,
      torrentCount: count
    )
  }
}

/// Timestamped bucket recording cumulative server transfer and footprint totals.
public struct TransferHistorySnapshot: Codable, Equatable, Hashable, Sendable {
  /// Start timestamp of the hour or day bucket.
  public let bucketStart: Date
  /// Timestamp when the snapshot was last updated.
  public let recordedAt: Date
  /// Total cumulative uploaded bytes at capture time.
  public let uploadedBytes: Int64
  /// Total cumulative downloaded bytes at capture time.
  public let downloadedBytes: Int64
  /// Total seeding footprint across loaded torrents in bytes.
  public let seedingFootprintBytes: Int64
  /// Total loaded torrent count.
  public let torrentCount: Int
  /// Per-tracker breakdown snapshots recorded at the same time.
  public let trackers: [TrackerHistorySnapshot]

  /// Creates a sanitized transfer history bucket snapshot.
  public init(
    bucketStart: Date,
    recordedAt: Date,
    uploadedBytes: Int64,
    downloadedBytes: Int64,
    seedingFootprintBytes: Int64,
    torrentCount: Int,
    trackers: [TrackerHistorySnapshot]
  ) {
    self.bucketStart = bucketStart
    self.recordedAt = recordedAt
    self.uploadedBytes = max(0, uploadedBytes)
    self.downloadedBytes = max(0, downloadedBytes)
    self.seedingFootprintBytes = max(0, seedingFootprintBytes)
    self.torrentCount = max(0, torrentCount)
    self.trackers = trackers
  }

  /// Decodes a transfer history bucket snapshot with backward-compatible defaults.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let bucketStart = try container.decode(Date.self, forKey: .bucketStart)
    let recordedAt =
      try container.decodeIfPresent(Date.self, forKey: .recordedAt) ?? bucketStart
    let uploaded = try container.decodeIfPresent(Int64.self, forKey: .uploadedBytes) ?? 0
    let downloaded = try container.decodeIfPresent(Int64.self, forKey: .downloadedBytes) ?? 0
    let footprint =
      try container.decodeIfPresent(Int64.self, forKey: .seedingFootprintBytes) ?? 0
    let count = try container.decodeIfPresent(Int.self, forKey: .torrentCount) ?? 0
    let trackers =
      try container.decodeIfPresent([TrackerHistorySnapshot].self, forKey: .trackers) ?? []
    self.init(
      bucketStart: bucketStart,
      recordedAt: recordedAt,
      uploadedBytes: uploaded,
      downloadedBytes: downloaded,
      seedingFootprintBytes: footprint,
      torrentCount: count,
      trackers: trackers
    )
  }

  /// Returns `true` when traffic and tracker metrics match another snapshot in the same bucket.
  public func hasSameMetrics(as other: TransferHistorySnapshot) -> Bool {
    bucketStart == other.bucketStart
      && uploadedBytes == other.uploadedBytes
      && downloadedBytes == other.downloadedBytes
      && seedingFootprintBytes == other.seedingFootprintBytes
      && torrentCount == other.torrentCount
      && trackers == other.trackers
  }
}

/// Retained hourly and daily transfer history timeline for a single server profile.
public struct ServerTransferHistory: Codable, Equatable, Hashable, Sendable {
  /// Maximum number of hourly buckets retained per server.
  public static let maxHourlyRetentionHours = 72
  /// Maximum number of daily buckets retained per server.
  public static let maxDailyRetentionDays = 365

  /// Chronologically sorted hourly history buckets.
  public var hourlySnapshots: [TransferHistorySnapshot]
  /// Chronologically sorted daily history buckets.
  public var dailySnapshots: [TransferHistorySnapshot]

  /// Empty transfer history instance.
  public static let empty = ServerTransferHistory(hourlySnapshots: [], dailySnapshots: [])

  /// Creates a server transfer history from hourly and daily snapshot arrays.
  public init(
    hourlySnapshots: [TransferHistorySnapshot] = [],
    dailySnapshots: [TransferHistorySnapshot] = []
  ) {
    self.hourlySnapshots = hourlySnapshots.sorted { $0.bucketStart < $1.bucketStart }
    self.dailySnapshots = dailySnapshots.sorted { $0.bucketStart < $1.bucketStart }
  }

  /// Decodes hourly and daily transfer snapshots.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let hourly =
      try container.decodeIfPresent([TransferHistorySnapshot].self, forKey: .hourlySnapshots) ?? []
    let daily =
      try container.decodeIfPresent([TransferHistorySnapshot].self, forKey: .dailySnapshots) ?? []
    self.init(hourlySnapshots: hourly, dailySnapshots: daily)
  }

  /// Records a snapshot into both the hourly (72h) and daily (365d) buckets.
  ///
  /// Returns `true` when a new bucket was inserted (useful for immediate disk flush).
  @discardableResult
  public mutating func record(
    analytics: SeedingAnalyticsSnapshot,
    at timestamp: Date,
    calendar: Calendar = .current
  ) -> Bool {
    recordChange(analytics: analytics, at: timestamp, calendar: calendar).insertedBucket
  }

  /// Records a snapshot into both hourly and daily buckets and reports whether
  /// a new bucket was inserted or any bucket metrics changed.
  @discardableResult
  public mutating func recordChange(
    analytics: SeedingAnalyticsSnapshot,
    at timestamp: Date,
    calendar: Calendar = .current
  ) -> (insertedBucket: Bool, didChange: Bool) {
    let hourStart = Self.alignedHourStart(for: timestamp, calendar: calendar)
    let dayStart = calendar.startOfDay(for: timestamp)

    let previousSnapshot = hourlySnapshots.last ?? dailySnapshots.last
    let totalUploaded: Int64
    let totalDownloaded: Int64
    if let cumulative = analytics.cumulative {
      totalUploaded = max(0, cumulative.uploadedBytes)
      totalDownloaded = max(0, cumulative.downloadedBytes)
    } else if let previousSnapshot {
      totalUploaded = max(
        previousSnapshot.uploadedBytes,
        max(0, analytics.totalLoadedUploadedBytes)
      )
      totalDownloaded = max(
        previousSnapshot.downloadedBytes,
        max(0, analytics.totalLoadedDownloadedBytes)
      )
    } else {
      totalUploaded = max(0, analytics.totalLoadedUploadedBytes)
      totalDownloaded = max(0, analytics.totalLoadedDownloadedBytes)
    }
    let trackerSnapshots = analytics.trackerBreakdown.map { row in
      TrackerHistorySnapshot(
        trackerHost: row.trackerHost,
        uploadedBytes: row.uploadedBytes,
        downloadedBytes: row.downloadedBytes,
        seedingFootprintBytes: row.seedingFootprintBytes,
        torrentCount: row.torrentCount
      )
    }

    let hourlySnapshot = TransferHistorySnapshot(
      bucketStart: hourStart,
      recordedAt: timestamp,
      uploadedBytes: totalUploaded,
      downloadedBytes: totalDownloaded,
      seedingFootprintBytes: analytics.totalSeedingFootprintBytes,
      torrentCount: analytics.totalTorrentCount,
      trackers: trackerSnapshots
    )
    let dailySnapshot = TransferHistorySnapshot(
      bucketStart: dayStart,
      recordedAt: timestamp,
      uploadedBytes: totalUploaded,
      downloadedBytes: totalDownloaded,
      seedingFootprintBytes: analytics.totalSeedingFootprintBytes,
      torrentCount: analytics.totalTorrentCount,
      trackers: trackerSnapshots
    )

    let hourResult = Self.upsert(hourlySnapshot, into: &hourlySnapshots)
    let dayResult = Self.upsert(dailySnapshot, into: &dailySnapshots)

    let hourCutoff =
      calendar.date(byAdding: .hour, value: -Self.maxHourlyRetentionHours, to: hourStart)
      ?? hourStart.addingTimeInterval(TimeInterval(-Self.maxHourlyRetentionHours * 3_600))
    let prevHourlyCount = hourlySnapshots.count
    hourlySnapshots.removeAll { $0.bucketStart < hourCutoff }
    let prunedHourly = hourlySnapshots.count != prevHourlyCount

    let dayCutoff =
      calendar.date(byAdding: .day, value: -Self.maxDailyRetentionDays, to: dayStart)
      ?? dayStart.addingTimeInterval(TimeInterval(-Self.maxDailyRetentionDays * 86_400))
    let prevDailyCount = dailySnapshots.count
    dailySnapshots.removeAll { $0.bucketStart < dayCutoff }
    let prunedDaily = dailySnapshots.count != prevDailyCount

    return (
      insertedBucket: hourResult.inserted || dayResult.inserted,
      didChange: hourResult.changed || dayResult.changed || prunedHourly || prunedDaily
    )
  }

  /// Returns sorted distinct tracker hosts present across history and optional live analytics.
  public func availableTrackerHosts(merging analytics: SeedingAnalyticsSnapshot? = nil) -> [String]
  {
    var hosts = Set<String>()
    for snapshot in hourlySnapshots {
      for tracker in snapshot.trackers {
        if let host = tracker.trackerHost, !host.isEmpty {
          hosts.insert(host)
        }
      }
    }
    for snapshot in dailySnapshots {
      for tracker in snapshot.trackers {
        if let host = tracker.trackerHost, !host.isEmpty {
          hosts.insert(host)
        }
      }
    }
    if let analytics {
      for row in analytics.trackerBreakdown {
        if let host = row.trackerHost, !host.isEmpty {
          hosts.insert(host)
        }
      }
    }
    return hosts.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
  }

  private static func alignedHourStart(for date: Date, calendar: Calendar) -> Date {
    if let interval = calendar.dateInterval(of: .hour, for: date) {
      return interval.start
    }
    let seconds = floor(date.timeIntervalSince1970 / 3_600) * 3_600
    return Date(timeIntervalSince1970: seconds)
  }

  private static func upsert(
    _ snapshot: TransferHistorySnapshot,
    into array: inout [TransferHistorySnapshot]
  ) -> (inserted: Bool, changed: Bool) {
    guard let last = array.last else {
      array.append(snapshot)
      return (inserted: true, changed: true)
    }
    if last.bucketStart == snapshot.bucketStart {
      if last.hasSameMetrics(as: snapshot) {
        return (inserted: false, changed: false)
      }
      array[array.count - 1] = snapshot
      return (inserted: false, changed: true)
    }
    if last.bucketStart < snapshot.bucketStart {
      array.append(snapshot)
      return (inserted: true, changed: true)
    }

    if let index = array.firstIndex(where: { $0.bucketStart == snapshot.bucketStart }) {
      if array[index].hasSameMetrics(as: snapshot) {
        return (inserted: false, changed: false)
      }
      array[index] = snapshot
      return (inserted: false, changed: true)
    }
    array.append(snapshot)
    array.sort { $0.bucketStart < $1.bucketStart }
    return (inserted: true, changed: true)
  }
}

/// Single time-bucket data point rendered in the transfer history chart.
public struct TransferHistoryChartPoint: Identifiable, Equatable, Sendable {
  /// Stable timestamp identifier in seconds since 1970.
  public let id: TimeInterval
  /// Start date of this chart bucket.
  public let bucketStart: Date
  /// Uploaded byte delta relative to the preceding bucket.
  public let uploadedDeltaBytes: Int64
  /// Downloaded byte delta relative to the preceding bucket.
  public let downloadedDeltaBytes: Int64
  /// Weighted share ratio at this bucket, if defined.
  public let weightedRatio: Double?
  /// Seeding footprint in bytes at this bucket.
  public let seedingFootprintBytes: Int64
  /// Loaded torrent count at this bucket.
  public let torrentCount: Int

  /// Creates a chart data point.
  public init(
    id: TimeInterval,
    bucketStart: Date,
    uploadedDeltaBytes: Int64,
    downloadedDeltaBytes: Int64,
    weightedRatio: Double?,
    seedingFootprintBytes: Int64,
    torrentCount: Int
  ) {
    self.id = id
    self.bucketStart = bucketStart
    self.uploadedDeltaBytes = uploadedDeltaBytes
    self.downloadedDeltaBytes = downloadedDeltaBytes
    self.weightedRatio = weightedRatio
    self.seedingFootprintBytes = seedingFootprintBytes
    self.torrentCount = torrentCount
  }
}

/// Aggregated chart series and interval totals derived from `ServerTransferHistory`.
public struct TransferHistorySeriesSummary: Equatable, Sendable {
  /// Ordered chart points within the selected range.
  public let points: [TransferHistoryChartPoint]
  /// Sum of upload deltas across `points`.
  public let totalUploadedDeltaBytes: Int64
  /// Sum of download deltas across `points`.
  public let totalDownloadedDeltaBytes: Int64
  /// Net upload minus download delta across `points`.
  public let netDeltaBytes: Int64
  /// Latest weighted share ratio in `points`, if available.
  public let latestRatio: Double?

  /// Creates a transfer history series summary.
  public init(
    points: [TransferHistoryChartPoint],
    totalUploadedDeltaBytes: Int64,
    totalDownloadedDeltaBytes: Int64,
    netDeltaBytes: Int64,
    latestRatio: Double?
  ) {
    self.points = points
    self.totalUploadedDeltaBytes = totalUploadedDeltaBytes
    self.totalDownloadedDeltaBytes = totalDownloadedDeltaBytes
    self.netDeltaBytes = netDeltaBytes
    self.latestRatio = latestRatio
  }
}

/// Projects `ServerTransferHistory` snapshots into delta-based chart points.
public enum TransferHistorySeriesBuilder {
  /// Builds chart points and totals for a time range and optional tracker scope.
  public static func build(
    from history: ServerTransferHistory,
    range: TransferHistoryTimeRange,
    trackerHost: String?,
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> TransferHistorySeriesSummary {
    let normalizedScopeHost: String?
    if let trackerHost {
      let normalized = TrackerHitAndRunOverride.normalizeHost(trackerHost)
      normalizedScopeHost = normalized.isEmpty ? nil : normalized
    } else {
      normalizedScopeHost = nil
    }

    let sourceSnapshots: [TransferHistorySnapshot]
    let cutoffDate: Date?

    switch range {
    case .day24h:
      sourceSnapshots = history.hourlySnapshots
      cutoffDate =
        calendar.date(byAdding: .hour, value: -24, to: now)
        ?? now.addingTimeInterval(-24 * 3_600)
    case .week7d:
      sourceSnapshots = history.dailySnapshots
      let todayStart = calendar.startOfDay(for: now)
      cutoffDate =
        calendar.date(byAdding: .day, value: -7, to: todayStart)
        ?? todayStart.addingTimeInterval(-7 * 86_400)
    case .month30d:
      sourceSnapshots = history.dailySnapshots
      let todayStart = calendar.startOfDay(for: now)
      cutoffDate =
        calendar.date(byAdding: .day, value: -30, to: todayStart)
        ?? todayStart.addingTimeInterval(-30 * 86_400)
    case .allTime:
      sourceSnapshots = history.dailySnapshots
      cutoffDate = nil
    }

    let sortedSnapshots = sourceSnapshots.sorted { $0.bucketStart < $1.bucketStart }
    guard !sortedSnapshots.isEmpty else {
      return TransferHistorySeriesSummary(
        points: [],
        totalUploadedDeltaBytes: 0,
        totalDownloadedDeltaBytes: 0,
        netDeltaBytes: 0,
        latestRatio: nil
      )
    }

    let firstIncludedIndex: Int
    if let cutoffDate {
      firstIncludedIndex =
        sortedSnapshots.firstIndex(where: { $0.bucketStart >= cutoffDate })
        ?? sortedSnapshots.endIndex
    } else {
      firstIncludedIndex = 0
    }

    guard firstIncludedIndex < sortedSnapshots.count else {
      return TransferHistorySeriesSummary(
        points: [],
        totalUploadedDeltaBytes: 0,
        totalDownloadedDeltaBytes: 0,
        netDeltaBytes: 0,
        latestRatio: nil
      )
    }

    var previousMetrics: BucketMetrics? =
      firstIncludedIndex > 0
      ? metrics(in: sortedSnapshots[firstIncludedIndex - 1], trackerHost: normalizedScopeHost)
      : nil

    var points: [TransferHistoryChartPoint] = []
    points.reserveCapacity(sortedSnapshots.count - firstIncludedIndex)

    var totalUploadedDelta: Int64 = 0
    var totalDownloadedDelta: Int64 = 0

    for snapshot in sortedSnapshots[firstIncludedIndex...] {
      let current = metrics(in: snapshot, trackerHost: normalizedScopeHost)
      let uploadedDelta: Int64
      let downloadedDelta: Int64
      if let previous = previousMetrics {
        uploadedDelta =
          current.uploadedBytes > previous.uploadedBytes
          ? (current.uploadedBytes - previous.uploadedBytes) : 0
        downloadedDelta =
          current.downloadedBytes > previous.downloadedBytes
          ? (current.downloadedBytes - previous.downloadedBytes) : 0
      } else {
        uploadedDelta = 0
        downloadedDelta = 0
      }

      totalUploadedDelta = SeedingAnalyticsBuilder.saturatingAdd(totalUploadedDelta, uploadedDelta)
      totalDownloadedDelta = SeedingAnalyticsBuilder.saturatingAdd(
        totalDownloadedDelta,
        downloadedDelta
      )

      let rawRatio = SeedingAnalyticsBuilder.weightedRatio(
        uploadedBytes: current.uploadedBytes,
        downloadedBytes: current.downloadedBytes
      )
      let finiteRatio: Double? = (rawRatio >= 0 && rawRatio.isFinite) ? rawRatio : nil

      points.append(
        TransferHistoryChartPoint(
          id: snapshot.bucketStart.timeIntervalSince1970,
          bucketStart: snapshot.bucketStart,
          uploadedDeltaBytes: uploadedDelta,
          downloadedDeltaBytes: downloadedDelta,
          weightedRatio: finiteRatio,
          seedingFootprintBytes: current.seedingFootprintBytes,
          torrentCount: current.torrentCount
        )
      )
      previousMetrics = current
    }

    let netDelta = SeedingAnalyticsBuilder.saturatingAdd(
      totalUploadedDelta,
      totalDownloadedDelta == Int64.min ? Int64.max : -totalDownloadedDelta
    )

    return TransferHistorySeriesSummary(
      points: points,
      totalUploadedDeltaBytes: totalUploadedDelta,
      totalDownloadedDeltaBytes: totalDownloadedDelta,
      netDeltaBytes: netDelta,
      latestRatio: points.last?.weightedRatio
    )
  }

  private struct BucketMetrics {
    let uploadedBytes: Int64
    let downloadedBytes: Int64
    let seedingFootprintBytes: Int64
    let torrentCount: Int
  }

  private static func metrics(
    in snapshot: TransferHistorySnapshot,
    trackerHost: String?
  ) -> BucketMetrics {
    guard let trackerHost else {
      return BucketMetrics(
        uploadedBytes: snapshot.uploadedBytes,
        downloadedBytes: snapshot.downloadedBytes,
        seedingFootprintBytes: snapshot.seedingFootprintBytes,
        torrentCount: snapshot.torrentCount
      )
    }

    if let match = snapshot.trackers.first(where: { $0.trackerHost == trackerHost }) {
      return BucketMetrics(
        uploadedBytes: match.uploadedBytes,
        downloadedBytes: match.downloadedBytes,
        seedingFootprintBytes: match.seedingFootprintBytes,
        torrentCount: match.torrentCount
      )
    }

    return BucketMetrics(
      uploadedBytes: 0,
      downloadedBytes: 0,
      seedingFootprintBytes: 0,
      torrentCount: 0
    )
  }
}
