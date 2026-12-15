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

  /// Creates a `WidgetHitAndRunTimer`.
  public init(
    id: String,
    torrentName: String,
    trackerHost: String?,
    remainingSeconds: Int64,
    progress: Double,
    remainingSummary: String
  ) {
    self.id = id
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
}

/// Redacted transfer, PT safety, and H&R countdown snapshot persisted for WidgetKit timelines.
public struct WidgetStatusSnapshot: Codable, Equatable, Sendable {
  /// Current schema version expected by `WidgetSnapshotStore`.
  public static let currentSchemaVersion = 1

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
    self.unsafeProtocols = unsafeProtocols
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

  /// Placeholder snapshot used by WidgetKit before live data arrives.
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
      let evaluation = hitAndRunPolicy.evaluate(for: torrent)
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
    } else if let firstErrored = erroredTorrents.first {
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
      unsafeProtocols: sessionConfig?.unsafeProtocols ?? [],
      isTurtleModeEnabled: sessionConfig?.altSpeedEnabled ?? false,
      uploadSpeedBytesPerSecond: isConnected ? uploadSpeed : 0,
      downloadSpeedBytesPerSecond: isConnected ? downloadSpeed : 0,
      activeTorrentCount: activeCount,
      seedingTorrentCount: seedingCount,
      pausedTorrentCount: pausedCount,
      totalTorrentCount: totalCount,
      errorTorrentCount: errorCount,
      protectedHitAndRunCount: protectedEntries.count,
      topHitAndRunTimers: topTimers,
      redactedErrorSummary: resolvedErrorSummary
    )
  }
}
