import Foundation

/// User-configured thresholds for tracker ratio and zero-upload download alerts.
public struct TrackerQuotaAlertPolicy: Codable, Equatable, Hashable, Sendable {
  /// Default minimum weighted ratio (`1.0`).
  public static let defaultMinTrackerWeightedRatio: Double = 1.0
  /// Upper bound on configurable ratio threshold.
  public static let maxAllowedRatioThreshold: Double = 10_000.0
  /// Default minimum tracker download volume before ratio alerts trigger (`1 GiB`).
  public static let defaultMinTrackerDownloadedBytes: Int64 = 1_073_741_824  // 1 GiB
  /// Default per-torrent download without upload threshold (`10 GiB`).
  public static let defaultMaxTorrentDownloadWithoutUploadBytes: Int64 = 10_737_418_240  // 10 GiB
  /// Maximum configurable byte budget (`1,000 TiB`).
  public static let maxAllowedByteBudget: Int64 = 1_099_511_627_776_000  // 1,000 TiB

  /// Whether quota alert evaluation is enabled.
  public var isEnabled: Bool
  /// Optional minimum weighted tracker ratio threshold.
  public var minTrackerWeightedRatio: Double? {
    didSet {
      let sanitized = Self.sanitizeRatio(minTrackerWeightedRatio)
      if sanitized != minTrackerWeightedRatio {
        minTrackerWeightedRatio = sanitized
      }
    }
  }
  /// Minimum bytes downloaded on a tracker before ratio alerts evaluate.
  public var minTrackerDownloadedBytesForRatioAlert: Int64 {
    didSet {
      let clamped = max(0, min(Self.maxAllowedByteBudget, minTrackerDownloadedBytesForRatioAlert))
      if clamped != minTrackerDownloadedBytesForRatioAlert {
        minTrackerDownloadedBytesForRatioAlert = clamped
      }
    }
  }
  /// Optional byte limit for downloads with zero uploaded bytes.
  public var maxTorrentDownloadWithoutUploadBytes: Int64? {
    didSet {
      let sanitized = Self.sanitizePositiveBytes(maxTorrentDownloadWithoutUploadBytes)
      if sanitized != maxTorrentDownloadWithoutUploadBytes {
        maxTorrentDownloadWithoutUploadBytes = sanitized
      }
    }
  }

  /// Creates a `TrackerQuotaAlertPolicy` with sanitized thresholds.
  public init(
    isEnabled: Bool = false,
    minTrackerWeightedRatio: Double? = TrackerQuotaAlertPolicy.defaultMinTrackerWeightedRatio,
    minTrackerDownloadedBytesForRatioAlert: Int64 =
      TrackerQuotaAlertPolicy.defaultMinTrackerDownloadedBytes,
    maxTorrentDownloadWithoutUploadBytes: Int64? =
      TrackerQuotaAlertPolicy.defaultMaxTorrentDownloadWithoutUploadBytes
  ) {
    self.isEnabled = isEnabled
    self.minTrackerWeightedRatio = Self.sanitizeRatio(minTrackerWeightedRatio)
    self.minTrackerDownloadedBytesForRatioAlert = max(
      0,
      min(Self.maxAllowedByteBudget, minTrackerDownloadedBytesForRatioAlert)
    )
    self.maxTorrentDownloadWithoutUploadBytes = Self.sanitizePositiveBytes(
      maxTorrentDownloadWithoutUploadBytes
    )
  }

  /// Decodes a `TrackerQuotaAlertPolicy` while sanitizing invalid numeric thresholds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
    let minRatio: Double?
    if container.contains(.minTrackerWeightedRatio) {
      minRatio = try container.decodeIfPresent(Double.self, forKey: .minTrackerWeightedRatio)
    } else {
      minRatio = Self.defaultMinTrackerWeightedRatio
    }
    let minDownloaded =
      try container.decodeIfPresent(Int64.self, forKey: .minTrackerDownloadedBytesForRatioAlert)
      ?? Self.defaultMinTrackerDownloadedBytes
    let maxNoUpload: Int64?
    if container.contains(.maxTorrentDownloadWithoutUploadBytes) {
      maxNoUpload = try container.decodeIfPresent(
        Int64.self,
        forKey: .maxTorrentDownloadWithoutUploadBytes
      )
    } else {
      maxNoUpload = Self.defaultMaxTorrentDownloadWithoutUploadBytes
    }
    self.init(
      isEnabled: isEnabled,
      minTrackerWeightedRatio: minRatio,
      minTrackerDownloadedBytesForRatioAlert: minDownloaded,
      maxTorrentDownloadWithoutUploadBytes: maxNoUpload
    )
  }

  /// Clamps an optional ratio threshold to `(0, maxAllowedRatioThreshold]`.
  public static func sanitizeRatio(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return min(value, maxAllowedRatioThreshold)
  }

  /// Clamps an optional positive byte threshold to `(0, maxAllowedByteBudget]`.
  public static func sanitizePositiveBytes(_ value: Int64?) -> Int64? {
    guard let value, value > 0 else { return nil }
    return min(value, maxAllowedByteBudget)
  }

  /// Converts a GiB value to clamped bytes.
  public static func bytes(fromGiB value: Double, minimumGiB: Double = 0) -> Int64 {
    let bytesPerGiB: Double = 1_073_741_824
    let maxGiB = Double(maxAllowedByteBudget) / bytesPerGiB
    let safeMin = max(0, minimumGiB.isFinite ? minimumGiB : 0)
    let finiteValue = value.isFinite ? value : safeMin
    let clamped = min(maxGiB, max(safeMin, finiteValue))
    return Int64(exactly: (clamped * bytesPerGiB).rounded(.down)) ?? maxAllowedByteBudget
  }
}

/// Active quota warning or critical alert surfaced by `TrackerQuotaAlertEvaluator`.
public struct TrackerQuotaAlert: Identifiable, Equatable, Hashable, Sendable {
  /// Severity level of the quota alert.
  public enum Severity: String, Equatable, Hashable, Sendable {
    /// Threshold crossed but not yet severe.
    case warning
    /// Threshold significantly exceeded.
    case critical
  }

  /// Discriminated alert kind and structured metadata.
  public enum Kind: Equatable, Hashable, Sendable {
    /// Weighted tracker share ratio dropped below policy threshold.
    case lowTrackerRatio(
      trackerHost: String,
      weightedRatio: Double,
      threshold: Double,
      uploadedBytes: Int64,
      downloadedBytes: Int64
    )
    /// Single torrent downloaded beyond budget with zero uploaded bytes.
    case torrentDownloadWithoutUpload(
      torrentID: TorrentID,
      torrentKey: String,
      torrentName: String,
      trackerHost: String?,
      downloadedBytes: Int64,
      budgetBytes: Int64
    )
  }

  /// Deterministic deduplication identifier for this alert.
  public let id: String
  /// Alert severity level.
  public let severity: Severity
  /// Structured alert classification.
  public let kind: Kind
  /// Redacted display title.
  public let title: String
  /// Redacted subtitle.
  public let subtitle: String
  /// Redacted detail text.
  public let detail: String

  /// Creates a `TrackerQuotaAlert`.
  public init(
    id: String,
    severity: Severity,
    kind: Kind,
    title: String,
    subtitle: String,
    detail: String
  ) {
    self.id = id
    self.severity = severity
    self.kind = kind
    self.title = title
    self.subtitle = subtitle
    self.detail = detail
  }
}

/// Evaluates seeding analytics and torrent stats against `TrackerQuotaAlertPolicy`.
public enum TrackerQuotaAlertEvaluator {
  /// Computes sorted quota alerts for the current snapshot and torrent list.
  public static func evaluate(
    snapshot: SeedingAnalyticsSnapshot,
    torrents: [Torrent],
    policy: TrackerQuotaAlertPolicy
  ) -> [TrackerQuotaAlert] {
    guard policy.isEnabled else { return [] }
    let sanitizedMinRatio = TrackerQuotaAlertPolicy.sanitizeRatio(policy.minTrackerWeightedRatio)
    let sanitizedNoUploadBudget = TrackerQuotaAlertPolicy.sanitizePositiveBytes(
      policy.maxTorrentDownloadWithoutUploadBytes
    )
    guard sanitizedMinRatio != nil || sanitizedNoUploadBudget != nil else { return [] }

    var lowRatioAlerts: [(ratio: Double, host: String, alert: TrackerQuotaAlert)] = []
    if let minRatio = sanitizedMinRatio {
      let minDownloaded = max(0, policy.minTrackerDownloadedBytesForRatioAlert)
      for row in snapshot.trackerBreakdown {
        guard let rawHost = row.trackerHost, !rawHost.isEmpty else { continue }
        let ratio = row.weightedRatio
        guard ratio >= 0, ratio.isFinite else { continue }
        guard row.downloadedBytes >= minDownloaded else { continue }
        guard ratio < minRatio else { continue }

        let safeHost = SensitiveTextRedactor.redactSensitiveText(
          TrackerHitAndRunOverride.normalizeHost(rawHost)
        )
        let severity: TrackerQuotaAlert.Severity = ratio < (minRatio * 0.5) ? .critical : .warning
        let alert = TrackerQuotaAlert(
          id: "low-ratio:\(safeHost)",
          severity: severity,
          kind: .lowTrackerRatio(
            trackerHost: safeHost,
            weightedRatio: ratio,
            threshold: minRatio,
            uploadedBytes: row.uploadedBytes,
            downloadedBytes: row.downloadedBytes
          ),
          title: L10n.format("Low tracker ratio on %@", safeHost),
          subtitle: L10n.format(
            "Ratio %@ (below %@)",
            Formatters.ratio(ratio),
            Formatters.ratio(minRatio)
          ),
          detail: L10n.format(
            "Uploaded %@ / Downloaded %@",
            Formatters.bytes(row.uploadedBytes),
            Formatters.bytes(row.downloadedBytes)
          )
        )
        lowRatioAlerts.append((ratio: ratio, host: safeHost, alert: alert))
      }
    }

    lowRatioAlerts.sort { lhs, rhs in
      if lhs.ratio != rhs.ratio {
        return lhs.ratio < rhs.ratio
      }
      return lhs.host.localizedCaseInsensitiveCompare(rhs.host) == .orderedAscending
    }

    var noUploadAlerts:
      [(downloaded: Int64, name: String, id: TorrentID, alert: TrackerQuotaAlert)] =
        []
    if let budget = TrackerQuotaAlertPolicy.sanitizePositiveBytes(
      policy.maxTorrentDownloadWithoutUploadBytes
    ) {
      for torrent in torrents {
        let downloaded = max(0, torrent.downloadedEver)
        let uploaded = max(0, torrent.uploadedEver)
        guard downloaded >= budget, uploaded == 0 else { continue }

        let safeName = SensitiveTextRedactor.redactSensitiveText(torrent.name)
        let safeHost = torrent.primaryTrackerHost.map {
          SensitiveTextRedactor.redactSensitiveText(TrackerHitAndRunOverride.normalizeHost($0))
        }
        let severity: TrackerQuotaAlert.Severity =
          downloaded >= (budget > Int64.max / 2 ? Int64.max : budget * 2) ? .critical : .warning
        let alert = TrackerQuotaAlert(
          id: "dl-no-ul:\(torrent.stableIdentityKey)",
          severity: severity,
          kind: .torrentDownloadWithoutUpload(
            torrentID: torrent.id,
            torrentKey: torrent.stableIdentityKey,
            torrentName: safeName,
            trackerHost: safeHost,
            downloadedBytes: downloaded,
            budgetBytes: budget
          ),
          title: L10n.format("Zero-upload download budget exceeded: %@", safeName),
          subtitle: safeHost ?? L10n.string("No Tracker"),
          detail: L10n.format(
            "Downloaded %@ with 0 B uploaded (limit %@)",
            Formatters.bytes(downloaded),
            Formatters.bytes(budget)
          )
        )
        noUploadAlerts.append(
          (downloaded: downloaded, name: safeName, id: torrent.id, alert: alert))
      }
    }

    noUploadAlerts.sort { lhs, rhs in
      if lhs.downloaded != rhs.downloaded {
        return lhs.downloaded > rhs.downloaded
      }
      let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if nameOrder != .orderedSame {
        return nameOrder == .orderedAscending
      }
      return lhs.id < rhs.id
    }

    return lowRatioAlerts.map(\.alert) + noUploadAlerts.map(\.alert)
  }
}
