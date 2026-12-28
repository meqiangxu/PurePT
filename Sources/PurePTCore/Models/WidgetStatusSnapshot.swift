import Foundation

/// Privacy-safe summary of a single H&R-protected torrent countdown for WidgetKit display.
public struct WidgetHitAndRunTimer: Codable, Identifiable, Equatable, Hashable, Sendable {
  /// Canonical torrent identifier string.
  public let id: String
  /// Redacted torrent display name.
  public let torrentName: String
  /// Normalized tracker host without scheme, path, or passkey.
  public let trackerHost: String?
  /// Remaining seeding duration in seconds (`>= 0`).
  public let remainingSeconds: Int64
  /// Normalized completion progress toward H&R clearance in `0...1`.
  public let progress: Double
  /// Redacted human-readable summary of remaining H&R obligations.
  public let remainingSummary: String

  private enum CodingKeys: String, CodingKey {
    case id
    case torrentName
    case trackerHost
    case remainingSeconds
    case progress
    case remainingSummary
  }

  /// Creates a `WidgetHitAndRunTimer`.
  public init(
    id: String,
    torrentName: String,
    trackerHost: String?,
    remainingSeconds: Int64,
    progress: Double,
    remainingSummary: String
  ) {
    self.id = SensitiveTextRedactor.redactSensitiveText(id)
    self.torrentName = SensitiveTextRedactor.redactSensitiveText(torrentName)
    if let trackerHost {
      let normalized = TrackerHitAndRunOverride.normalizeHost(trackerHost)
      self.trackerHost = normalized.isEmpty ? nil : normalized
    } else {
      self.trackerHost = nil
    }
    self.remainingSeconds = max(0, remainingSeconds)
    self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
    self.remainingSummary = SensitiveTextRedactor.redactSensitiveText(remainingSummary)
  }

  /// Decodes a `WidgetHitAndRunTimer` while redacting secrets, normalizing host, and clamping.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let id = try container.decode(String.self, forKey: .id)
    let torrentName = try container.decode(String.self, forKey: .torrentName)
    let trackerHost = try container.decodeIfPresent(String.self, forKey: .trackerHost)
    let remainingSeconds = try container.decode(Int64.self, forKey: .remainingSeconds)
    let progress = try container.decode(Double.self, forKey: .progress)
    let remainingSummary = try container.decode(String.self, forKey: .remainingSummary)
    self.init(
      id: id,
      torrentName: torrentName,
      trackerHost: trackerHost,
      remainingSeconds: remainingSeconds,
      progress: progress,
      remainingSummary: remainingSummary
    )
  }
}

/// Redacted transfer, PT safety, and H&R countdown snapshot persisted for WidgetKit timelines.
public struct WidgetStatusSnapshot: Codable, Equatable, Sendable {
  /// Current schema version expected by `WidgetSnapshotStore`.
  public static let currentSchemaVersion = 1
  /// Stable WidgetKit kind identifier shared between `PurePT` and `PurePTWidget`.
  public static let widgetKind = "com.purept.app.status-widget"
  /// Default maximum snapshot age in seconds (`5` minutes) before expiring to stale.
  public static let defaultStaleAfterSeconds: TimeInterval = 300
  /// Minimum permitted stale threshold in seconds (`1` minute).
  public static let minimumStaleAfterSeconds: TimeInterval = 60
  /// Maximum permitted stale threshold in seconds (`24` hours).
  public static let maximumStaleAfterSeconds: TimeInterval = 86_400
  /// Maximum tolerated future clock skew in seconds (`1` minute) before failing closed to stale.
  public static let maximumFutureSkewSeconds: TimeInterval = 60

  /// Freshness classification of a persisted snapshot evaluated at a reference timestamp.
  public enum Freshness: Equatable, Sendable {
    /// Snapshot timestamp is within the valid freshness window.
    case fresh
    /// Snapshot timestamp is missing, invalid, future-skewed, or past the expiration threshold.
    case stale
  }

  /// Clamps `interval` to `60s...86400s`, falling back to `defaultStaleAfterSeconds`.
  public static func sanitizedStaleAfterInterval(_ interval: TimeInterval) -> TimeInterval {
    guard interval.isFinite else {
      return defaultStaleAfterSeconds
    }
    return min(max(interval, minimumStaleAfterSeconds), maximumStaleAfterSeconds)
  }

  /// Evaluates whether this snapshot is fresh or stale relative to `referenceDate`.
  public func freshness(
    at referenceDate: Date,
    staleAfter: TimeInterval = WidgetStatusSnapshot.defaultStaleAfterSeconds,
    maxFutureSkew: TimeInterval = WidgetStatusSnapshot.maximumFutureSkewSeconds
  ) -> Freshness {
    let updatedTimestamp = updatedAt.timeIntervalSince1970
    let referenceTimestamp = referenceDate.timeIntervalSince1970
    guard updatedTimestamp.isFinite, updatedTimestamp > 0, referenceTimestamp.isFinite else {
      return .stale
    }
    let sanitizedStaleAfter = Self.sanitizedStaleAfterInterval(staleAfter)
    let sanitizedSkew =
      maxFutureSkew.isFinite ? max(0, maxFutureSkew) : Self.maximumFutureSkewSeconds
    let age = referenceTimestamp - updatedTimestamp
    guard age.isFinite, age >= -sanitizedSkew, age < sanitizedStaleAfter else {
      return .stale
    }
    return .fresh
  }

  /// Returns the date when this snapshot expires to stale relative to `referenceDate`, or `nil`
  /// if it is already stale.
  public func staleExpirationDate(
    relativeTo referenceDate: Date,
    staleAfter: TimeInterval = WidgetStatusSnapshot.defaultStaleAfterSeconds,
    maxFutureSkew: TimeInterval = WidgetStatusSnapshot.maximumFutureSkewSeconds
  ) -> Date? {
    let sanitizedStaleAfter = Self.sanitizedStaleAfterInterval(staleAfter)
    guard
      freshness(
        at: referenceDate,
        staleAfter: sanitizedStaleAfter,
        maxFutureSkew: maxFutureSkew
      ) == .fresh
    else {
      return nil
    }
    let expiration = updatedAt.addingTimeInterval(sanitizedStaleAfter)
    guard expiration.timeIntervalSince1970.isFinite, expiration > referenceDate else {
      return nil
    }
    return expiration
  }

  /// Snapshot schema version.
  public let schemaVersion: Int
  /// Timestamp when the snapshot was generated.
  public let updatedAt: Date
  /// Active server profile identifier.
  public let serverID: UUID
  /// Redacted display name of the active server profile.
  public let serverName: String
  /// Backend engine kind for the active server profile.
  public let engine: EngineKind
  /// Whether PurePT is currently connected to the daemon.
  public let isConnected: Bool
  /// Whether DHT, PEX, and LPD are all verified disabled.
  public let isPTSafe: Bool
  /// Names of any unsafe peer discovery protocols currently active.
  public let unsafeProtocols: [String]
  /// Whether Turtle Mode (alt-speed) is enabled.
  public let isTurtleModeEnabled: Bool
  /// Global upload speed in bytes/sec (`>= 0`).
  public let uploadSpeedBytesPerSecond: Int64
  /// Global download speed in bytes/sec (`>= 0`).
  public let downloadSpeedBytesPerSecond: Int64
  /// Count of currently active torrents.
  public let activeTorrentCount: Int
  /// Count of seeding or queued-to-seed torrents.
  public let seedingTorrentCount: Int
  /// Count of paused torrents.
  public let pausedTorrentCount: Int
  /// Total torrent count on the server.
  public let totalTorrentCount: Int
  /// Count of torrents reporting tracker or local errors.
  public let errorTorrentCount: Int
  /// Count of torrents currently under H&R protection.
  public let protectedHitAndRunCount: Int
  /// Closest H&R countdown timers sorted by smallest remaining time ascending.
  public let topHitAndRunTimers: [WidgetHitAndRunTimer]
  /// Redacted connection or tracker error summary, if any.
  public let redactedErrorSummary: String?

  private enum CodingKeys: String, CodingKey {
    case schemaVersion
    case updatedAt
    case serverID
    case serverName
    case engine
    case isConnected
    case isPTSafe
    case unsafeProtocols
    case isTurtleModeEnabled
    case uploadSpeedBytesPerSecond
    case downloadSpeedBytesPerSecond
    case activeTorrentCount
    case seedingTorrentCount
    case pausedTorrentCount
    case totalTorrentCount
    case errorTorrentCount
    case protectedHitAndRunCount
    case topHitAndRunTimers
    case redactedErrorSummary
  }

  /// Creates a redacted `WidgetStatusSnapshot`.
  public init(
    schemaVersion: Int = WidgetStatusSnapshot.currentSchemaVersion,
    updatedAt: Date = Date(),
    serverID: UUID,
    serverName: String,
    engine: EngineKind,
    isConnected: Bool,
    isPTSafe: Bool,
    unsafeProtocols: [String],
    isTurtleModeEnabled: Bool,
    uploadSpeedBytesPerSecond: Int64,
    downloadSpeedBytesPerSecond: Int64,
    activeTorrentCount: Int,
    seedingTorrentCount: Int,
    pausedTorrentCount: Int,
    totalTorrentCount: Int,
    errorTorrentCount: Int,
    protectedHitAndRunCount: Int,
    topHitAndRunTimers: [WidgetHitAndRunTimer],
    redactedErrorSummary: String?
  ) {
    self.schemaVersion = schemaVersion
    self.updatedAt = updatedAt
    self.serverID = serverID
    self.serverName = SensitiveTextRedactor.redactSensitiveText(serverName)
    self.engine = engine
    self.isConnected = isConnected
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols.map { SensitiveTextRedactor.redactSensitiveText($0) }
    self.isTurtleModeEnabled = isTurtleModeEnabled
    self.uploadSpeedBytesPerSecond = max(0, uploadSpeedBytesPerSecond)
    self.downloadSpeedBytesPerSecond = max(0, downloadSpeedBytesPerSecond)
    self.activeTorrentCount = max(0, activeTorrentCount)
    self.seedingTorrentCount = max(0, seedingTorrentCount)
    self.pausedTorrentCount = max(0, pausedTorrentCount)
    self.totalTorrentCount = max(0, totalTorrentCount)
    self.errorTorrentCount = max(0, errorTorrentCount)
    self.protectedHitAndRunCount = max(0, protectedHitAndRunCount)
    self.topHitAndRunTimers = topHitAndRunTimers
    if let redactedErrorSummary {
      let cleaned = SensitiveTextRedactor.redactSensitiveText(
        redactedErrorSummary.trimmingCharacters(in: .whitespacesAndNewlines)
      )
      self.redactedErrorSummary = cleaned.isEmpty ? nil : cleaned
    } else {
      self.redactedErrorSummary = nil
    }
  }

  /// Decodes a `WidgetStatusSnapshot` while redacting secrets and clamping numeric fields.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
    let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    let serverID = try container.decode(UUID.self, forKey: .serverID)
    let serverName = try container.decode(String.self, forKey: .serverName)
    let engine = try container.decode(EngineKind.self, forKey: .engine)
    let isConnected = try container.decode(Bool.self, forKey: .isConnected)
    let isPTSafe = try container.decode(Bool.self, forKey: .isPTSafe)
    let unsafeProtocols = try container.decode([String].self, forKey: .unsafeProtocols)
    let isTurtleModeEnabled = try container.decode(Bool.self, forKey: .isTurtleModeEnabled)
    let uploadSpeed = try container.decode(Int64.self, forKey: .uploadSpeedBytesPerSecond)
    let downloadSpeed = try container.decode(Int64.self, forKey: .downloadSpeedBytesPerSecond)
    let activeCount = try container.decode(Int.self, forKey: .activeTorrentCount)
    let seedingCount = try container.decode(Int.self, forKey: .seedingTorrentCount)
    let pausedCount = try container.decode(Int.self, forKey: .pausedTorrentCount)
    let totalCount = try container.decode(Int.self, forKey: .totalTorrentCount)
    let errorCount = try container.decode(Int.self, forKey: .errorTorrentCount)
    let protectedCount = try container.decode(Int.self, forKey: .protectedHitAndRunCount)
    let topTimers = try container.decode([WidgetHitAndRunTimer].self, forKey: .topHitAndRunTimers)
    let errorSummary = try container.decodeIfPresent(String.self, forKey: .redactedErrorSummary)
    self.init(
      schemaVersion: schemaVersion,
      updatedAt: updatedAt,
      serverID: serverID,
      serverName: serverName,
      engine: engine,
      isConnected: isConnected,
      isPTSafe: isPTSafe,
      unsafeProtocols: unsafeProtocols,
      isTurtleModeEnabled: isTurtleModeEnabled,
      uploadSpeedBytesPerSecond: uploadSpeed,
      downloadSpeedBytesPerSecond: downloadSpeed,
      activeTorrentCount: activeCount,
      seedingTorrentCount: seedingCount,
      pausedTorrentCount: pausedCount,
      totalTorrentCount: totalCount,
      errorTorrentCount: errorCount,
      protectedHitAndRunCount: protectedCount,
      topHitAndRunTimers: topTimers,
      redactedErrorSummary: errorSummary
    )
  }

  /// Sample snapshot reserved strictly for WidgetKit gallery previews and placeholder skeletons.
  public static let placeholder = WidgetStatusSnapshot(
    schemaVersion: WidgetStatusSnapshot.currentSchemaVersion,
    updatedAt: Date(timeIntervalSince1970: 0),
    serverID: ServerProfile.defaultLocal.id,
    serverName: "PurePT",
    engine: .transmission,
    isConnected: true,
    isPTSafe: true,
    unsafeProtocols: [],
    isTurtleModeEnabled: false,
    uploadSpeedBytesPerSecond: 1_572_864,
    downloadSpeedBytesPerSecond: 262_144,
    activeTorrentCount: 3,
    seedingTorrentCount: 12,
    pausedTorrentCount: 1,
    totalTorrentCount: 13,
    errorTorrentCount: 0,
    protectedHitAndRunCount: 2,
    topHitAndRunTimers: [
      WidgetHitAndRunTimer(
        id: "placeholder-1",
        torrentName: "Linux.ISO.24.04.x64",
        trackerHost: "tracker.example.org",
        remainingSeconds: 18_000,
        progress: 0.75,
        remainingSummary: "5.0h more"
      )
    ],
    redactedErrorSummary: nil
  )

  /// Builds a privacy-safe `WidgetStatusSnapshot` from current daemon state.
  public static func build(
    profile: ServerProfile,
    sessionStats: SessionStats?,
    sessionConfig: SessionConfig?,
    torrents: [Torrent],
    hitAndRunPolicy: HitAndRunPolicy,
    precomputedHitAndRunEvaluations: [TorrentID: HitAndRunEvaluation]? = nil,
    trackerProfiles: [TrackerProfile] = [],
    isConnected: Bool,
    connectionError: String? = nil,
    now: Date = Date(),
    maxHitAndRunTimers: Int = 5
  ) -> WidgetStatusSnapshot {
    let uploadSpeed = max(
      0,
      sessionStats?.uploadSpeed
        ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateUpload)) }
    )
    let downloadSpeed = max(
      0,
      sessionStats?.downloadSpeed
        ?? torrents.reduce(Int64(0)) { $0.saturatingAdding(max(0, $1.rateDownload)) }
    )

    let activeCount = max(0, sessionStats?.activeTorrentCount ?? torrents.filter(\.isActive).count)
    let seedingCount = torrents.filter { $0.status.isSeedingGroup }.count
    let pausedCount = max(
      0,
      sessionStats?.pausedTorrentCount ?? torrents.filter { $0.status.isPaused }.count
    )
    let totalCount = max(torrents.count, max(0, sessionStats?.torrentCount ?? torrents.count))

    let erroredTorrents = torrents.filter(\.hasError)
    let errorCount = erroredTorrents.count

    var protectedEntries: [(torrent: Torrent, evaluation: HitAndRunEvaluation)] = []
    for torrent in torrents {
      let evaluation =
        precomputedHitAndRunEvaluations?[torrent.id]
        ?? hitAndRunPolicy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
      if evaluation.isProtected {
        protectedEntries.append((torrent, evaluation))
      }
    }

    let sortedTimers = protectedEntries.sorted { lhs, rhs in
      let lhsHasDuration =
        lhs.evaluation.requiredSeedSeconds != nil && !lhs.evaluation.isDurationMet
      let rhsHasDuration =
        rhs.evaluation.requiredSeedSeconds != nil && !rhs.evaluation.isDurationMet
      if lhsHasDuration != rhsHasDuration {
        return lhsHasDuration
      }
      if lhs.evaluation.remainingSeedSeconds != rhs.evaluation.remainingSeedSeconds {
        return lhs.evaluation.remainingSeedSeconds < rhs.evaluation.remainingSeedSeconds
      }
      let nameCmp = lhs.torrent.name.localizedCaseInsensitiveCompare(rhs.torrent.name)
      if nameCmp != .orderedSame {
        return nameCmp == .orderedAscending
      }
      return lhs.torrent.id.rawValue < rhs.torrent.id.rawValue
    }

    let timerLimit = max(0, maxHitAndRunTimers)
    let topTimers = sortedTimers.prefix(timerLimit).map { item in
      let rawHost = item.torrent.primaryTrackerHost ?? item.torrent.allTrackerHosts.first
      let normalizedHost = rawHost.map(TrackerHitAndRunOverride.normalizeHost)
      let safeHost = (normalizedHost?.isEmpty == false) ? normalizedHost : nil
      return WidgetHitAndRunTimer(
        id: item.torrent.id.rawValue,
        torrentName: item.torrent.name,
        trackerHost: safeHost,
        remainingSeconds: item.evaluation.remainingSeedSeconds,
        progress: item.evaluation.progress,
        remainingSummary: item.evaluation.shortRemainingSummary
      )
    }

    let resolvedErrorSummary: String?
    if let connectionError,
      !connectionError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      resolvedErrorSummary = connectionError
    } else if isConnected, let firstErrored = erroredTorrents.first {
      resolvedErrorSummary = firstErrored.displayErrorMessage
    } else {
      resolvedErrorSummary = nil
    }

    return WidgetStatusSnapshot(
      schemaVersion: WidgetStatusSnapshot.currentSchemaVersion,
      updatedAt: now,
      serverID: profile.id,
      serverName: profile.name,
      engine: profile.engine,
      isConnected: isConnected,
      isPTSafe: isConnected && (sessionConfig?.isPTSafe ?? false),
      unsafeProtocols: isConnected ? (sessionConfig?.unsafeProtocols ?? []) : [],
      isTurtleModeEnabled: isConnected && (sessionConfig?.altSpeedEnabled ?? false),
      uploadSpeedBytesPerSecond: isConnected ? uploadSpeed : 0,
      downloadSpeedBytesPerSecond: isConnected ? downloadSpeed : 0,
      activeTorrentCount: isConnected ? activeCount : 0,
      seedingTorrentCount: isConnected ? seedingCount : 0,
      pausedTorrentCount: isConnected ? pausedCount : 0,
      totalTorrentCount: isConnected ? totalCount : 0,
      errorTorrentCount: isConnected ? errorCount : 0,
      protectedHitAndRunCount: isConnected ? protectedEntries.count : 0,
      topHitAndRunTimers: isConnected ? topTimers : [],
      redactedErrorSummary: resolvedErrorSummary
    )
  }
}
