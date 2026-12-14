import Foundation

enum TransferHistoryTimeRange: String, CaseIterable, Identifiable, Sendable {
  case day24h = "24h"
  case week7d = "7d"
  case month30d = "30d"
  case allTime = "All Time"

  var id: String { rawValue }

  var localizedTitle: String {
    L10n.string(rawValue)
  }
}

enum TransferHistoryChartMetric: String, CaseIterable, Identifiable, Sendable {
  case transferDelta = "Upload & Download"
  case weightedRatio = "Ratio Trend"

  var id: String { rawValue }

  var localizedTitle: String {
    L10n.string(rawValue)
  }
}

struct TrackerHistorySnapshot: Codable, Equatable, Hashable, Sendable {
  let trackerHost: String?
  let uploadedBytes: Int64
  let downloadedBytes: Int64
  let seedingFootprintBytes: Int64
  let torrentCount: Int

  init(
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

  init(from decoder: any Decoder) throws {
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

struct TransferHistorySnapshot: Codable, Equatable, Hashable, Sendable {
  let bucketStart: Date
  let recordedAt: Date
  let uploadedBytes: Int64
  let downloadedBytes: Int64
  let seedingFootprintBytes: Int64
  let torrentCount: Int
  let trackers: [TrackerHistorySnapshot]

  init(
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

  init(from decoder: any Decoder) throws {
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

  func hasSameMetrics(as other: TransferHistorySnapshot) -> Bool {
    bucketStart == other.bucketStart
      && uploadedBytes == other.uploadedBytes
      && downloadedBytes == other.downloadedBytes
      && seedingFootprintBytes == other.seedingFootprintBytes
      && torrentCount == other.torrentCount
      && trackers == other.trackers
  }
}

struct ServerTransferHistory: Codable, Equatable, Hashable, Sendable {
  static let maxHourlyRetentionHours = 72
  static let maxDailyRetentionDays = 365

  var hourlySnapshots: [TransferHistorySnapshot]
  var dailySnapshots: [TransferHistorySnapshot]

  static let empty = ServerTransferHistory(hourlySnapshots: [], dailySnapshots: [])

  init(
    hourlySnapshots: [TransferHistorySnapshot] = [],
    dailySnapshots: [TransferHistorySnapshot] = []
  ) {
    self.hourlySnapshots = hourlySnapshots.sorted { $0.bucketStart < $1.bucketStart }
    self.dailySnapshots = dailySnapshots.sorted { $0.bucketStart < $1.bucketStart }
  }

  init(from decoder: any Decoder) throws {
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
  mutating func record(
    analytics: SeedingAnalyticsSnapshot,
    at timestamp: Date,
    calendar: Calendar = .current
  ) -> Bool {
    recordChange(analytics: analytics, at: timestamp, calendar: calendar).insertedBucket
  }

  /// Records a snapshot into both hourly and daily buckets and reports whether
  /// a new bucket was inserted or any bucket metrics changed.
  @discardableResult
  mutating func recordChange(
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

  func availableTrackerHosts(merging analytics: SeedingAnalyticsSnapshot? = nil) -> [String] {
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

struct TransferHistoryChartPoint: Identifiable, Equatable, Sendable {
  let id: TimeInterval
  let bucketStart: Date
  let uploadedDeltaBytes: Int64
  let downloadedDeltaBytes: Int64
  let weightedRatio: Double?
  let seedingFootprintBytes: Int64
  let torrentCount: Int
}

struct TransferHistorySeriesSummary: Equatable, Sendable {
  let points: [TransferHistoryChartPoint]
  let totalUploadedDeltaBytes: Int64
  let totalDownloadedDeltaBytes: Int64
  let netDeltaBytes: Int64
  let latestRatio: Double?
}

enum TransferHistorySeriesBuilder {
  static func build(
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
