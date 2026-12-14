import Foundation
import UniformTypeIdentifiers

/// Scope of a seeding analytics report export.
public enum SeedingExportScope: String, CaseIterable, Identifiable, Sendable {
  /// Aggregated per-tracker statistics.
  case trackerStatistics = "tracker-statistics"
  /// Detailed per-torrent inventory rows.
  case torrentInventory = "torrent-inventory"

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }
}

/// Supported file formats for seeding report exports.
public enum SeedingExportFormat: String, CaseIterable, Identifiable, Sendable {
  /// Comma-separated values format.
  case csv
  /// Pretty-printed JSON format.
  case json

  /// Stable identifier matching the raw string value.
  public var id: String { rawValue }

  /// Canonical file extension for the export format.
  public var fileExtension: String { rawValue }

  /// Uniform type identifier corresponding to this export format.
  public var utType: UTType {
    switch self {
    case .csv: return .commaSeparatedText
    case .json: return .json
    }
  }
}

/// Builds sanitized CSV and JSON seeding reports for trackers and torrents.
public enum SeedingReportExporter {
  private struct ExportServerMetadata: Codable, Equatable, Sendable {
    let name: String
    let address: String
  }

  private struct TrackerStatsRowPayload: Codable, Equatable, Sendable {
    let trackerHost: String
    let isUnknownTracker: Bool
    let torrentCount: Int
    let activeTorrentCount: Int
    let seedingTorrentCount: Int
    let errorCount: Int
    let seedingFootprintBytes: Int64
    let totalSizeBytes: Int64
    let uploadedBytes: Int64
    let downloadedBytes: Int64
    let netBufferBytes: Int64
    let weightedRatio: Double?
    let ratioDisplay: String
    let seedingShare: Double
    let uploadShare: Double
    let uploadRateBytesPerSecond: Int64
    let downloadRateBytesPerSecond: Int64
  }

  private struct TrackerStatsReportPayload: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let exportedAt: Date
    let server: ExportServerMetadata
    let totalTorrentCount: Int
    let totalSeedingFootprintBytes: Int64
    let totalLoadedUploadedBytes: Int64
    let totalLoadedDownloadedBytes: Int64
    let loadedWeightedRatio: Double?
    let loadedWeightedRatioDisplay: String
    let trackers: [TrackerStatsRowPayload]
  }

  private struct TorrentInventoryRowPayload: Codable, Equatable, Sendable {
    let id: TorrentID
    let name: String
    let trackerHost: String
    let redactedAnnounceURLs: [String]
    let status: String
    let totalSizeBytes: Int64
    let completedBytes: Int64
    let uploadedBytes: Int64
    let downloadedBytes: Int64
    let uploadRatio: Double?
    let ratioDisplay: String
    let uploadRateBytesPerSecond: Int64
    let downloadRateBytesPerSecond: Int64
    let seedingSeconds: Int64
    let labels: [String]
    let errorMessage: String
  }

  private struct TorrentInventoryReportPayload: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let exportedAt: Date
    let server: ExportServerMetadata
    let torrentCount: Int
    let torrents: [TorrentInventoryRowPayload]
  }

  /// Generates a sanitized default export filename for the given report parameters.
  public static func defaultFileName(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    profileName: String,
    exportedAt: Date = Date()
  ) -> String {
    let sanitizedProfile = sanitizeFileNameComponent(profileName)
    let dateFormatter = DateFormatter()
    dateFormatter.calendar = Calendar(identifier: .gregorian)
    dateFormatter.locale = Locale(identifier: "en_US_POSIX")
    dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    dateFormatter.dateFormat = "yyyyMMdd-HHmmss"
    let stamp = dateFormatter.string(from: exportedAt)
    return "PurePT-\(sanitizedProfile)-\(scope.rawValue)-\(stamp).\(format.fileExtension)"
  }

  /// Serializes tracker statistics or torrent inventory into CSV or JSON bytes.
  public static func exportData(
    scope: SeedingExportScope,
    format: SeedingExportFormat,
    snapshot: SeedingAnalyticsSnapshot,
    torrents: [Torrent],
    profile: ServerProfile,
    exportedAt: Date = Date()
  ) throws -> Data {
    let metadata = ExportServerMetadata(
      name: SensitiveTextRedactor.redactSensitiveText(profile.name),
      address: SensitiveTextRedactor.redactSensitiveText(profile.displayAddress)
    )

    switch (scope, format) {
    case (.trackerStatistics, .csv):
      return Data(trackerStatisticsCSV(snapshot: snapshot).utf8)
    case (.trackerStatistics, .json):
      let payload = makeTrackerStatsPayload(
        snapshot: snapshot,
        server: metadata,
        exportedAt: exportedAt
      )
      return try encodeJSON(payload)
    case (.torrentInventory, .csv):
      return Data(torrentInventoryCSV(torrents: torrents).utf8)
    case (.torrentInventory, .json):
      let payload = makeTorrentInventoryPayload(
        torrents: torrents,
        server: metadata,
        exportedAt: exportedAt
      )
      return try encodeJSON(payload)
    }
  }

  /// Escapes a CSV field and optionally neutralizes spreadsheet formula prefixes.
  public static func escapeCSVField(_ value: String, neutralizeFormulas: Bool = true) -> String {
    var field = value
    if neutralizeFormulas, let first = field.first,
      first == "=" || first == "+" || first == "-" || first == "@" || first == "\t"
        || first == "\r"
    {
      field = "'" + field
    }
    let needsQuotes =
      field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r")
    guard needsQuotes else { return field }
    let escaped = field.replacingOccurrences(of: "\"", with: "\"\"")
    return "\"\(escaped)\""
  }

  private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(value)
  }

  private static func sanitizedRatio(_ raw: Double) -> Double? {
    (raw >= 0 && raw.isFinite) ? raw : nil
  }

  private static func sanitizedHost(_ rawHost: String?) -> String {
    guard let rawHost else { return "" }
    let normalized = TrackerHitAndRunOverride.normalizeHost(rawHost)
    return SensitiveTextRedactor.redactSensitiveText(normalized)
  }

  private static func makeTrackerStatsPayload(
    snapshot: SeedingAnalyticsSnapshot,
    server: ExportServerMetadata,
    exportedAt: Date
  ) -> TrackerStatsReportPayload {
    let rows = snapshot.trackerBreakdown.map { row in
      let host = row.trackerHost.map { sanitizedHost($0) } ?? ""
      let displayHost = host.isEmpty ? "unknown" : host
      let ratio = sanitizedRatio(row.weightedRatio)
      let netBuffer = SeedingAnalyticsBuilder.saturatingAdd(
        row.uploadedBytes,
        row.downloadedBytes == Int64.min ? Int64.max : -row.downloadedBytes
      )
      return TrackerStatsRowPayload(
        trackerHost: displayHost,
        isUnknownTracker: row.isUnknownTracker,
        torrentCount: row.torrentCount,
        activeTorrentCount: row.activeTorrentCount,
        seedingTorrentCount: row.seedingTorrentCount,
        errorCount: row.errorCount,
        seedingFootprintBytes: row.seedingFootprintBytes,
        totalSizeBytes: row.totalSizeBytes,
        uploadedBytes: row.uploadedBytes,
        downloadedBytes: row.downloadedBytes,
        netBufferBytes: netBuffer,
        weightedRatio: ratio,
        ratioDisplay: Formatters.ratio(row.weightedRatio),
        seedingShare: row.seedingShare.isFinite ? row.seedingShare : 0,
        uploadShare: row.uploadShare.isFinite ? row.uploadShare : 0,
        uploadRateBytesPerSecond: row.uploadRateBytesPerSecond,
        downloadRateBytesPerSecond: row.downloadRateBytesPerSecond
      )
    }

    return TrackerStatsReportPayload(
      schemaVersion: 1,
      exportedAt: exportedAt,
      server: server,
      totalTorrentCount: snapshot.totalTorrentCount,
      totalSeedingFootprintBytes: snapshot.totalSeedingFootprintBytes,
      totalLoadedUploadedBytes: snapshot.totalLoadedUploadedBytes,
      totalLoadedDownloadedBytes: snapshot.totalLoadedDownloadedBytes,
      loadedWeightedRatio: sanitizedRatio(snapshot.loadedWeightedRatio),
      loadedWeightedRatioDisplay: Formatters.ratio(snapshot.loadedWeightedRatio),
      trackers: rows
    )
  }

  private static func makeTorrentInventoryPayload(
    torrents: [Torrent],
    server: ExportServerMetadata,
    exportedAt: Date
  ) -> TorrentInventoryReportPayload {
    let rows = torrents.map { torrent in
      let host = sanitizedHost(torrent.primaryTrackerHost)
      let redactedURLs = torrent.trackerStats.map(\.redactedAnnounceURL)
      let ratio = sanitizedRatio(torrent.uploadRatio)
      let rawError = torrent.displayErrorMessage ?? torrent.trimmedErrorString
      let redactedError = SensitiveTextRedactor.redactSensitiveText(rawError)
      return TorrentInventoryRowPayload(
        id: torrent.id,
        name: SensitiveTextRedactor.redactSensitiveText(torrent.name),
        trackerHost: host.isEmpty ? "unknown" : host,
        redactedAnnounceURLs: redactedURLs,
        status: torrent.status.rawValueLabel,
        totalSizeBytes: max(0, torrent.effectiveTotalBytes),
        completedBytes: max(0, torrent.completedBytes),
        uploadedBytes: max(0, torrent.uploadedEver),
        downloadedBytes: max(0, torrent.downloadedEver),
        uploadRatio: ratio,
        ratioDisplay: Formatters.ratio(torrent.uploadRatio),
        uploadRateBytesPerSecond: max(0, torrent.rateUpload),
        downloadRateBytesPerSecond: max(0, torrent.rateDownload),
        seedingSeconds: max(0, torrent.secondsSeeding),
        labels: torrent.labels.map { SensitiveTextRedactor.redactSensitiveText($0) },
        errorMessage: redactedError
      )
    }

    return TorrentInventoryReportPayload(
      schemaVersion: 1,
      exportedAt: exportedAt,
      server: server,
      torrentCount: rows.count,
      torrents: rows
    )
  }

  private static func trackerStatisticsCSV(snapshot: SeedingAnalyticsSnapshot) -> String {
    let header = [
      "tracker_host",
      "torrent_count",
      "active_torrents",
      "seeding_torrents",
      "error_count",
      "seeding_footprint_bytes",
      "total_size_bytes",
      "uploaded_bytes",
      "downloaded_bytes",
      "net_buffer_bytes",
      "weighted_ratio",
      "seeding_share",
      "upload_share",
      "upload_rate_bps",
      "download_rate_bps",
    ].joined(separator: ",")

    var lines = [header]
    lines.reserveCapacity(snapshot.trackerBreakdown.count + 1)

    for row in snapshot.trackerBreakdown {
      let host = row.trackerHost.map { sanitizedHost($0) } ?? "unknown"
      let netBuffer = SeedingAnalyticsBuilder.saturatingAdd(
        row.uploadedBytes,
        row.downloadedBytes == Int64.min ? Int64.max : -row.downloadedBytes
      )
      let seedingShare = String(
        format: "%.4f",
        locale: Locale(identifier: "en_US_POSIX"),
        row.seedingShare.isFinite ? row.seedingShare : 0
      )
      let uploadShare = String(
        format: "%.4f",
        locale: Locale(identifier: "en_US_POSIX"),
        row.uploadShare.isFinite ? row.uploadShare : 0
      )
      let ratioValue: String
      if let finite = sanitizedRatio(row.weightedRatio) {
        ratioValue = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), finite)
      } else {
        ratioValue = Formatters.ratio(row.weightedRatio)
      }

      let columns = [
        escapeCSVField(host.isEmpty ? "unknown" : host),
        "\(row.torrentCount)",
        "\(row.activeTorrentCount)",
        "\(row.seedingTorrentCount)",
        "\(row.errorCount)",
        "\(row.seedingFootprintBytes)",
        "\(row.totalSizeBytes)",
        "\(row.uploadedBytes)",
        "\(row.downloadedBytes)",
        "\(netBuffer)",
        escapeCSVField(ratioValue, neutralizeFormulas: false),
        seedingShare,
        uploadShare,
        "\(row.uploadRateBytesPerSecond)",
        "\(row.downloadRateBytesPerSecond)",
      ]
      lines.append(columns.joined(separator: ","))
    }

    return lines.joined(separator: "\n") + "\n"
  }

  private static func torrentInventoryCSV(torrents: [Torrent]) -> String {
    let header = [
      "id",
      "name",
      "tracker_host",
      "redacted_announce_urls",
      "status",
      "total_size_bytes",
      "completed_bytes",
      "uploaded_bytes",
      "downloaded_bytes",
      "upload_ratio",
      "upload_rate_bps",
      "download_rate_bps",
      "seeding_seconds",
      "labels",
      "error_message",
    ].joined(separator: ",")

    var lines = [header]
    lines.reserveCapacity(torrents.count + 1)

    for torrent in torrents {
      let host = sanitizedHost(torrent.primaryTrackerHost)
      let urls = torrent.trackerStats.map(\.redactedAnnounceURL).joined(separator: "; ")
      let labels = torrent.labels.map { SensitiveTextRedactor.redactSensitiveText($0) }
        .joined(separator: "; ")
      let rawError = torrent.displayErrorMessage ?? torrent.trimmedErrorString
      let redactedError = SensitiveTextRedactor.redactSensitiveText(rawError)
      let ratioValue: String
      if let finite = sanitizedRatio(torrent.uploadRatio) {
        ratioValue = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), finite)
      } else {
        ratioValue = Formatters.ratio(torrent.uploadRatio)
      }

      let columns = [
        escapeCSVField(torrent.id.rawValue),
        escapeCSVField(SensitiveTextRedactor.redactSensitiveText(torrent.name)),
        escapeCSVField(host.isEmpty ? "unknown" : host),
        escapeCSVField(urls),
        escapeCSVField(torrent.status.rawValueLabel),
        "\(max(0, torrent.effectiveTotalBytes))",
        "\(max(0, torrent.completedBytes))",
        "\(max(0, torrent.uploadedEver))",
        "\(max(0, torrent.downloadedEver))",
        escapeCSVField(ratioValue, neutralizeFormulas: false),
        "\(max(0, torrent.rateUpload))",
        "\(max(0, torrent.rateDownload))",
        "\(max(0, torrent.secondsSeeding))",
        escapeCSVField(labels),
        escapeCSVField(redactedError),
      ]
      lines.append(columns.joined(separator: ","))
    }

    return lines.joined(separator: "\n") + "\n"
  }

  private static func sanitizeFileNameComponent(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let replaced = raw.unicodeScalars.map { scalar -> Character in
      allowed.contains(scalar) ? Character(scalar) : "-"
    }
    let collapsed = String(replaced)
      .replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
      .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return collapsed.isEmpty ? "Server" : String(collapsed.prefix(32))
  }
}

extension TorrentStatus {
  fileprivate var rawValueLabel: String {
    switch self {
    case .stopped: return "stopped"
    case .checkWait: return "check-wait"
    case .check: return "checking"
    case .downloadWait: return "download-wait"
    case .download: return "downloading"
    case .seedWait: return "seed-wait"
    case .seed: return "seeding"
    }
  }
}
