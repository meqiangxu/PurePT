import Foundation

/// Operational health state of a server in the multi-server fleet.
public enum FleetHealthStatus: String, Equatable, Hashable, Sendable {
  /// Background monitoring is disabled for this unselected profile.
  case unmonitored
  /// Initial connection or poll is in flight.
  case connecting
  /// Connected, PT Safe Mode verified (or unknown), and no torrent/RPC errors.
  case healthy
  /// Connected with a non-fatal warning (PT Safe Mode disabled or torrent tracker errors).
  case warning
  /// Disconnected or RPC failure.
  case error
}

/// Memory-compact torrent summary stored per server for fleet overview and cross-server search.
public struct FleetTorrentSummary: Identifiable, Equatable, Hashable, Sendable {
  /// Canonical torrent identifier (infohash-first with numeric fallback).
  public let id: TorrentID
  /// Display name of the torrent.
  public let name: String
  /// True when the daemon provided an explicit name rather than a missing-field fallback.
  public let hasNameEvidence: Bool
  /// Current Transmission lifecycle status.
  public let status: TorrentStatus
  /// True when the daemon provided a recognized status rather than a fallback.
  public let hasStatusEvidence: Bool
  /// Completion fraction in `0...1`.
  public let percentDone: Double
  /// Total payload size in bytes.
  public let totalSize: Int64
  /// Current download rate in bytes per second.
  public let rateDownload: Int64
  /// Current upload rate in bytes per second.
  public let rateUpload: Int64
  /// Whether the torrent has a local or tracker error.
  public let hasError: Bool
  /// True when the error originated from a tracker warning or announce failure.
  public let hasTrackerAnnounceError: Bool
  /// Passkey-redacted error description, if any.
  public let redactedErrorMessage: String?
  /// Primary normalized tracker hostname, if available.
  public let primaryTrackerHost: String?
  /// All normalized tracker hostnames associated with this torrent.
  public let allTrackerHosts: [String]
  /// Normalized torrent labels.
  public let labels: [String]
  /// Backend-local Transmission numeric ID for duplicate-hash disambiguation, if any.
  public let transmissionID: Int?
  /// Normalized daemon category name, or `nil` when uncategorized or unknown.
  public let category: String?
  /// True when the summary carries explicit category evidence (uncategorized vs unknown).
  public let hasCategoryEvidence: Bool
  /// Passkey-redacted download directory path, or `nil` when omitted by the summary.
  public let downloadDir: String?
  /// Share ratio reported by the summary, or `nil` when omitted or non-finite.
  public let uploadRatio: Double?
  /// Cumulative seeding duration in seconds, or `nil` when omitted.
  public let secondsSeeding: Int64?
  /// Unix timestamp when the torrent was added, or `nil` when omitted.
  public let addedDate: TimeInterval?
  /// Lifetime uploaded bytes, or `nil` when omitted.
  public let uploadedEver: Int64?
  /// Connected peer count, or `nil` when omitted.
  public let peersConnected: Int?
  /// Whether the torrent has the BitTorrent private flag set (`nil` when unknown).
  public let isPrivate: Bool?
  /// Whether the torrent is completed (`nil` when completion evidence is missing).
  public let isCompleted: Bool?
  /// True when tracker metadata was explicitly included in the summary payload.
  public let hasTrackerEvidence: Bool

  /// Stable cross-session key derived from `id`.
  public var stableIdentityKey: String {
    id.stableIdentityKey
  }

  /// True when upload or download rate is greater than zero.
  public var isActive: Bool {
    rateDownload > 0 || rateUpload > 0
  }

  /// Creates a compact summary from a full `Torrent` model.
  public init(torrent: Torrent) {
    let dir: String? =
      torrent.telemetry.downloadDir
        && !torrent.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? torrent.downloadDir
      : nil
    let ratio: Double? =
      torrent.telemetry.ratio && (torrent.uploadRatio.isFinite || torrent.uploadRatio == -2)
      ? torrent.uploadRatio
      : nil
    let completed: Bool? =
      (torrent.telemetry.completion && torrent.telemetry.progress) ? torrent.isCompleted : nil
    self.init(
      id: torrent.id,
      name: torrent.name,
      hasNameEvidence: torrent.telemetry.name,
      status: torrent.status,
      hasStatusEvidence: torrent.telemetry.status,
      percentDone: torrent.displayedProgress,
      totalSize: torrent.totalSize,
      rateDownload: torrent.rateDownload,
      rateUpload: torrent.rateUpload,
      hasError: torrent.hasError,
      hasTrackerAnnounceError: torrent.hasTrackerAnnounceError,
      redactedErrorMessage: torrent.displayErrorMessage,
      primaryTrackerHost: torrent.primaryTrackerHost,
      allTrackerHosts: torrent.allTrackerHosts,
      labels: torrent.labels,
      transmissionID: torrent.transmissionID,
      category: torrent.telemetry.category ? torrent.category : nil,
      hasCategoryEvidence: torrent.telemetry.category,
      downloadDir: dir,
      uploadRatio: ratio,
      secondsSeeding: torrent.telemetry.seedingTime ? max(0, torrent.secondsSeeding) : nil,
      addedDate: torrent.telemetry.addedDate && torrent.addedDate > 0 ? torrent.addedDate : nil,
      uploadedEver: torrent.telemetry.uploadedEver ? max(0, torrent.uploadedEver) : nil,
      peersConnected: torrent.telemetry.peersConnected ? max(0, torrent.peersConnected) : nil,
      isPrivate: torrent.isPrivateUnknown ? nil : torrent.isPrivate,
      isCompleted: completed,
      hasTrackerEvidence: torrent.telemetry.trackerStats
    )
  }

  /// Creates a `FleetTorrentSummary` with explicit values and redacted errors.
  public init(
    id: TorrentID,
    name: String,
    hasNameEvidence: Bool = true,
    status: TorrentStatus,
    hasStatusEvidence: Bool = true,
    percentDone: Double,
    totalSize: Int64,
    rateDownload: Int64,
    rateUpload: Int64,
    hasError: Bool,
    hasTrackerAnnounceError: Bool = false,
    redactedErrorMessage: String? = nil,
    primaryTrackerHost: String? = nil,
    allTrackerHosts: [String] = [],
    labels: [String] = [],
    transmissionID: Int? = nil,
    category: String? = nil,
    hasCategoryEvidence: Bool = false,
    downloadDir: String? = nil,
    uploadRatio: Double? = nil,
    secondsSeeding: Int64? = nil,
    addedDate: TimeInterval? = nil,
    uploadedEver: Int64? = nil,
    peersConnected: Int? = nil,
    isPrivate: Bool? = nil,
    isCompleted: Bool? = nil,
    hasTrackerEvidence: Bool = true
  ) {
    self.id = id
    self.name = SensitiveTextRedactor.redactSensitiveText(name)
    self.hasNameEvidence = hasNameEvidence
    self.status = status
    self.hasStatusEvidence = hasStatusEvidence
    if percentDone.isFinite {
      self.percentDone = min(max(percentDone, 0), 1)
    } else {
      self.percentDone = 0
    }
    self.totalSize = max(0, totalSize)
    self.rateDownload = max(0, rateDownload)
    self.rateUpload = max(0, rateUpload)
    self.hasError = hasError
    self.hasTrackerAnnounceError = hasError && hasTrackerAnnounceError
    if let redactedErrorMessage, !redactedErrorMessage.isEmpty {
      self.redactedErrorMessage = SensitiveTextRedactor.redactSensitiveText(redactedErrorMessage)
    } else {
      self.redactedErrorMessage = nil
    }
    let cleanedHosts = Self.deduplicateNonEmpty(allTrackerHosts)
    let normalizedPrimary = primaryTrackerHost?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let normalizedPrimary, !normalizedPrimary.isEmpty {
      self.primaryTrackerHost = normalizedPrimary
      if cleanedHosts.contains(normalizedPrimary) {
        self.allTrackerHosts = cleanedHosts
      } else {
        self.allTrackerHosts = [normalizedPrimary] + cleanedHosts
      }
    } else {
      self.primaryTrackerHost = cleanedHosts.first
      self.allTrackerHosts = cleanedHosts
    }
    self.labels = Self.deduplicateNonEmpty(labels.map(SensitiveTextRedactor.redactSensitiveText))
    self.transmissionID = transmissionID
    let normalizedCategory = TorrentCategoryUtility.normalizeName(category)
    self.category = hasCategoryEvidence || normalizedCategory != nil ? normalizedCategory : nil
    self.hasCategoryEvidence = hasCategoryEvidence || normalizedCategory != nil
    if let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmedDir.isEmpty
    {
      self.downloadDir = SensitiveTextRedactor.redactSensitiveText(trimmedDir)
    } else {
      self.downloadDir = nil
    }
    if let uploadRatio, uploadRatio.isFinite || uploadRatio == -2 {
      self.uploadRatio = uploadRatio
    } else {
      self.uploadRatio = nil
    }
    self.secondsSeeding = secondsSeeding.map { max(0, $0) }
    if let addedDate, addedDate.isFinite, addedDate > 0 {
      self.addedDate = addedDate
    } else {
      self.addedDate = nil
    }
    self.uploadedEver = uploadedEver.map { max(0, $0) }
    self.peersConnected = peersConnected.map { max(0, $0) }
    self.isPrivate = isPrivate
    self.isCompleted = isCompleted
    self.hasTrackerEvidence = hasTrackerEvidence || self.primaryTrackerHost != nil
  }

  private init(
    copying source: FleetTorrentSummary,
    rateDownload: Int64,
    rateUpload: Int64,
    percentDone: Double,
    peersConnected: Int??
  ) {
    self.id = source.id
    self.name = source.name
    self.hasNameEvidence = source.hasNameEvidence
    self.status = source.status
    self.hasStatusEvidence = source.hasStatusEvidence
    self.percentDone = percentDone.isFinite ? min(max(percentDone, 0), 1) : source.percentDone
    self.totalSize = source.totalSize
    self.rateDownload = max(0, rateDownload)
    self.rateUpload = max(0, rateUpload)
    self.hasError = source.hasError
    self.hasTrackerAnnounceError = source.hasTrackerAnnounceError
    self.redactedErrorMessage = source.redactedErrorMessage
    self.primaryTrackerHost = source.primaryTrackerHost
    self.allTrackerHosts = source.allTrackerHosts
    self.labels = source.labels
    self.transmissionID = source.transmissionID
    self.category = source.category
    self.hasCategoryEvidence = source.hasCategoryEvidence
    self.downloadDir = source.downloadDir
    self.uploadRatio = source.uploadRatio
    self.secondsSeeding = source.secondsSeeding
    self.addedDate = source.addedDate
    self.uploadedEver = source.uploadedEver
    if let peersConnected {
      self.peersConnected = peersConnected.map { max(0, $0) }
    } else {
      self.peersConnected = source.peersConnected
    }
    self.isPrivate = source.isPrivate
    self.isCompleted = source.isCompleted
    self.hasTrackerEvidence = source.hasTrackerEvidence
  }

  /// Returns a copy with only volatile rate/progress fields replaced without re-redacting strings.
  public func updatingRates(
    rateDownload: Int64,
    rateUpload: Int64,
    percentDone: Double? = nil,
    peersConnected: Int?? = nil
  ) -> FleetTorrentSummary {
    FleetTorrentSummary(
      copying: self,
      rateDownload: rateDownload,
      rateUpload: rateUpload,
      percentDone: percentDone ?? self.percentDone,
      peersConnected: peersConnected
    )
  }

  private static func deduplicateNonEmpty(_ values: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []
    for value in values {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
      result.append(trimmed)
    }
    return result
  }
}

/// Live or cached telemetry snapshot for a single server profile in the fleet.
public struct FleetServerSnapshot: Identifiable, Equatable, Sendable {
  /// Server profile identifier.
  public let id: UUID
  /// Display name of the server profile.
  public let profileName: String
  /// Formatted `host:port` address.
  public let displayAddress: String
  /// BitTorrent daemon engine kind for this server.
  public let engine: EngineKind
  /// Whether this profile is currently selected in the main window.
  public let isSelected: Bool
  /// Whether background monitoring is enabled for this profile.
  public let isMonitoringEnabled: Bool
  /// Derived health status for UI indicators.
  public let health: FleetHealthStatus
  /// Whether the daemon is currently reachable and responding.
  public let isConnected: Bool
  /// Aggregate download speed in bytes per second.
  public let downloadSpeed: Int64
  /// Aggregate upload speed in bytes per second.
  public let uploadSpeed: Int64
  /// Number of active torrents on this server.
  public let activeTorrentCount: Int
  /// Total number of torrents on this server.
  public let totalTorrentCount: Int
  /// Number of torrents reporting errors on this server.
  public let errorTorrentCount: Int
  /// Whether PT Safe Mode is verified (`nil` when session config is not yet fetched).
  public let isPTSafe: Bool?
  /// Unsafe discovery protocols reported by `SessionConfig` (e.g., `["DHT", "PEX"]`).
  public let unsafeProtocols: [String]
  /// Redacted last RPC or connection error message, if any.
  public let lastErrorMessage: String?
  /// Timestamp of the last completed poll or live sync.
  public let lastUpdatedAt: Date?
  /// Monotonic connection generation assigned when this snapshot's endpoint or session was created.
  public let connectionGeneration: UInt64
  /// Compact torrent summaries for cross-server search.
  public let torrentSummaries: [FleetTorrentSummary]
  /// True when this snapshot included an explicit secondary tracker inspection for Errors.
  public let didInspectTrackersForErrors: Bool
  /// True when an error-filter tracker inspection did not finish for every candidate torrent.
  public let hasIncompleteTrackerInspection: Bool

  /// Creates a `FleetServerSnapshot` with clamped counts and redacted error text.
  public init(
    id: UUID,
    profileName: String,
    displayAddress: String,
    engine: EngineKind = .transmission,
    isSelected: Bool,
    isMonitoringEnabled: Bool,
    health: FleetHealthStatus,
    isConnected: Bool,
    downloadSpeed: Int64,
    uploadSpeed: Int64,
    activeTorrentCount: Int,
    totalTorrentCount: Int,
    errorTorrentCount: Int,
    isPTSafe: Bool?,
    unsafeProtocols: [String] = [],
    lastErrorMessage: String? = nil,
    lastUpdatedAt: Date? = nil,
    connectionGeneration: UInt64 = 0,
    torrentSummaries: [FleetTorrentSummary] = [],
    didInspectTrackersForErrors: Bool = false,
    hasIncompleteTrackerInspection: Bool = false
  ) {
    self.id = id
    self.profileName = SensitiveTextRedactor.redactSensitiveText(profileName)
    self.displayAddress = SensitiveTextRedactor.redactSensitiveText(displayAddress)
    self.engine = engine
    self.isSelected = isSelected
    self.isMonitoringEnabled = isMonitoringEnabled
    self.health = health
    self.isConnected = isConnected
    self.downloadSpeed = max(0, downloadSpeed)
    self.uploadSpeed = max(0, uploadSpeed)
    self.activeTorrentCount = max(0, activeTorrentCount)
    self.totalTorrentCount = max(0, totalTorrentCount)
    self.errorTorrentCount = max(0, errorTorrentCount)
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols
    if let lastErrorMessage, !lastErrorMessage.isEmpty {
      self.lastErrorMessage = SensitiveTextRedactor.redactSensitiveText(lastErrorMessage)
    } else {
      self.lastErrorMessage = nil
    }
    self.lastUpdatedAt = lastUpdatedAt
    self.connectionGeneration = connectionGeneration
    self.torrentSummaries = torrentSummaries
    self.didInspectTrackersForErrors = didInspectTrackersForErrors
    self.hasIncompleteTrackerInspection = hasIncompleteTrackerInspection
  }

  /// Derives a consistent `FleetHealthStatus` from connection, PT safety, and error state.
  public static func deriveHealth(
    isMonitoringEnabled: Bool,
    isConnected: Bool,
    isPTSafe: Bool?,
    errorTorrentCount: Int,
    lastErrorMessage: String?
  ) -> FleetHealthStatus {
    if !isMonitoringEnabled {
      return .unmonitored
    }
    if !isConnected {
      if let lastErrorMessage, !lastErrorMessage.isEmpty {
        return .error
      }
      return .connecting
    }
    if isPTSafe == false || errorTorrentCount > 0 {
      return .warning
    }
    return .healthy
  }

  /// Returns an unmonitored placeholder snapshot for an opt-out background profile.
  public static func unmonitored(
    for profile: ServerProfile,
    isSelected: Bool = false,
    connectionGeneration: UInt64 = 0
  ) -> FleetServerSnapshot {
    FleetServerSnapshot(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      engine: profile.engine,
      isSelected: isSelected,
      isMonitoringEnabled: false,
      health: .unmonitored,
      isConnected: false,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: nil,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: nil,
      connectionGeneration: connectionGeneration,
      torrentSummaries: []
    )
  }

  /// Returns an initial connecting placeholder snapshot for a monitored profile.
  public static func connecting(
    for profile: ServerProfile,
    isSelected: Bool = false,
    connectionGeneration: UInt64 = 0
  ) -> FleetServerSnapshot {
    FleetServerSnapshot(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.activeDisplayAddress,
      engine: profile.engine,
      isSelected: isSelected,
      isMonitoringEnabled: true,
      health: .connecting,
      isConnected: false,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: nil,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: nil,
      connectionGeneration: connectionGeneration,
      torrentSummaries: []
    )
  }
}

/// Combined stats and compact torrent summaries fetched in a single fleet poll.
public struct FleetPollTelemetry: Equatable, Sendable {
  /// Global daemon transfer statistics.
  public let stats: SessionStats
  /// Compact torrent summaries for cross-server search and error counts.
  public let summaries: [FleetTorrentSummary]
  /// True when an optional tracker inspection failed or skipped one or more candidate torrents.
  public let hasIncompleteTrackerInspection: Bool

  /// Creates a `FleetPollTelemetry`.
  public init(
    stats: SessionStats,
    summaries: [FleetTorrentSummary],
    hasIncompleteTrackerInspection: Bool = false
  ) {
    self.stats = stats
    self.summaries = summaries
    self.hasIncompleteTrackerInspection = hasIncompleteTrackerInspection
  }
}

/// Endpoint probe records and pending confirmation state captured with a fleet snapshot update.
public struct FleetEndpointStateUpdate: Equatable, Sendable {
  /// Recorded endpoint probe outcomes keyed by endpoint UUID.
  public let records: [UUID: ServerEndpointConnectionRecord]
  /// Pending endpoint identity confirmation request awaiting user review, if any.
  public let pendingConfirmation: ServerEndpointSwitchConfirmationRequest?

  /// Creates a `FleetEndpointStateUpdate`.
  public init(
    records: [UUID: ServerEndpointConnectionRecord] = [:],
    pendingConfirmation: ServerEndpointSwitchConfirmationRequest? = nil
  ) {
    self.records = records
    self.pendingConfirmation = pendingConfirmation
  }
}

/// Monotonically sequenced and endpoint-tagged fleet snapshot update emitted by `FleetMonitor`.
public struct FleetSnapshotUpdate: Equatable, Sendable {
  /// Strictly increasing sequence number assigned by `FleetMonitor`.
  public let sequence: UInt64
  /// Deterministic connection token (`ServerProfile.fleetConnectionToken`) for this snapshot.
  public let connectionToken: String
  /// Monotonic connection generation assigned by `FleetMonitor` for this profile's session.
  public let connectionGeneration: UInt64
  /// Updated server telemetry snapshot.
  public let snapshot: FleetServerSnapshot
  /// Verified active endpoint targeted when this snapshot was produced.
  public let activeEndpoint: ServerEndpoint?
  /// Time of the session check or connection failure, independent of telemetry-only polls.
  public let safetyUpdatedAt: Date?
  /// Endpoint probe records and confirmation state captured atomically with this update.
  public let endpointState: FleetEndpointStateUpdate?

  /// Creates a `FleetSnapshotUpdate`.
  public init(
    sequence: UInt64,
    connectionToken: String,
    connectionGeneration: UInt64 = 0,
    snapshot: FleetServerSnapshot,
    activeEndpoint: ServerEndpoint? = nil,
    safetyUpdatedAt: Date? = nil,
    endpointState: FleetEndpointStateUpdate? = nil
  ) {
    self.safetyUpdatedAt = safetyUpdatedAt
    self.sequence = sequence
    self.connectionToken = connectionToken
    self.connectionGeneration = connectionGeneration
    self.snapshot = snapshot
    self.activeEndpoint = activeEndpoint
    self.endpointState = endpointState
  }
}

/// Lightweight per-server telemetry without `torrentSummaries`, safe for 120Hz UI observation.
public struct FleetServerTelemetry: Identifiable, Equatable, Sendable {
  /// Server profile identifier.
  public let id: UUID
  /// Display name of the server profile.
  public let profileName: String
  /// Formatted `host:port` address.
  public let displayAddress: String
  /// BitTorrent daemon engine kind for this server.
  public let engine: EngineKind
  /// Whether this profile is currently selected in the main window.
  public let isSelected: Bool
  /// Whether background monitoring is enabled for this profile.
  public let isMonitoringEnabled: Bool
  /// Derived health status for UI indicators.
  public let health: FleetHealthStatus
  /// Whether the daemon is currently reachable and responding.
  public let isConnected: Bool
  /// Aggregate download speed in bytes per second.
  public let downloadSpeed: Int64
  /// Aggregate upload speed in bytes per second.
  public let uploadSpeed: Int64
  /// Number of active torrents on this server.
  public let activeTorrentCount: Int
  /// Total number of torrents on this server.
  public let totalTorrentCount: Int
  /// Number of torrents reporting errors on this server.
  public let errorTorrentCount: Int
  /// Whether PT Safe Mode is verified (`nil` when session config is not yet fetched).
  public let isPTSafe: Bool?
  /// Unsafe discovery protocols reported by `SessionConfig` (e.g., `["DHT", "PEX"]`).
  public let unsafeProtocols: [String]
  /// Redacted last RPC or connection error message, if any.
  public let lastErrorMessage: String?
  /// Timestamp of the last completed poll or live sync.
  public let lastUpdatedAt: Date?
  /// Monotonic connection generation assigned when this telemetry's endpoint/session was created.
  public let connectionGeneration: UInt64

  /// Creates a `FleetServerTelemetry` with clamped counts and redacted error text.
  public init(
    id: UUID,
    profileName: String,
    displayAddress: String,
    engine: EngineKind = .transmission,
    isSelected: Bool,
    isMonitoringEnabled: Bool,
    health: FleetHealthStatus,
    isConnected: Bool,
    downloadSpeed: Int64,
    uploadSpeed: Int64,
    activeTorrentCount: Int,
    totalTorrentCount: Int,
    errorTorrentCount: Int,
    isPTSafe: Bool?,
    unsafeProtocols: [String] = [],
    lastErrorMessage: String? = nil,
    lastUpdatedAt: Date? = nil,
    connectionGeneration: UInt64 = 0
  ) {
    self.id = id
    self.profileName = SensitiveTextRedactor.redactSensitiveText(profileName)
    self.displayAddress = SensitiveTextRedactor.redactSensitiveText(displayAddress)
    self.engine = engine
    self.isSelected = isSelected
    self.isMonitoringEnabled = isMonitoringEnabled
    self.health = health
    self.isConnected = isConnected
    self.downloadSpeed = max(0, downloadSpeed)
    self.uploadSpeed = max(0, uploadSpeed)
    self.activeTorrentCount = max(0, activeTorrentCount)
    self.totalTorrentCount = max(0, totalTorrentCount)
    self.errorTorrentCount = max(0, errorTorrentCount)
    self.isPTSafe = isPTSafe
    self.unsafeProtocols = unsafeProtocols
    if let lastErrorMessage, !lastErrorMessage.isEmpty {
      self.lastErrorMessage = SensitiveTextRedactor.redactSensitiveText(lastErrorMessage)
    } else {
      self.lastErrorMessage = nil
    }
    self.lastUpdatedAt = lastUpdatedAt
    self.connectionGeneration = connectionGeneration
  }

  /// Creates a `FleetServerTelemetry` from a `FleetServerSnapshot`, discarding `torrentSummaries`.
  public init(snapshot: FleetServerSnapshot) {
    self.id = snapshot.id
    self.profileName = snapshot.profileName
    self.displayAddress = snapshot.displayAddress
    self.engine = snapshot.engine
    self.isSelected = snapshot.isSelected
    self.isMonitoringEnabled = snapshot.isMonitoringEnabled
    self.health = snapshot.health
    self.isConnected = snapshot.isConnected
    self.downloadSpeed = snapshot.downloadSpeed
    self.uploadSpeed = snapshot.uploadSpeed
    self.activeTorrentCount = snapshot.activeTorrentCount
    self.totalTorrentCount = snapshot.totalTorrentCount
    self.errorTorrentCount = snapshot.errorTorrentCount
    self.isPTSafe = snapshot.isPTSafe
    self.unsafeProtocols = snapshot.unsafeProtocols
    self.lastErrorMessage = snapshot.lastErrorMessage
    self.lastUpdatedAt = snapshot.lastUpdatedAt
    self.connectionGeneration = snapshot.connectionGeneration
  }

  /// Returns an unmonitored placeholder telemetry for an opt-out background profile.
  public static func unmonitored(
    for profile: ServerProfile,
    isSelected: Bool = false
  ) -> FleetServerTelemetry {
    FleetServerTelemetry(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.displayAddress,
      engine: profile.engine,
      isSelected: isSelected,
      isMonitoringEnabled: false,
      health: .unmonitored,
      isConnected: false,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: nil,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: nil
    )
  }

  /// Returns an initial connecting placeholder telemetry for a monitored profile.
  public static func connecting(
    for profile: ServerProfile,
    isSelected: Bool = false
  ) -> FleetServerTelemetry {
    FleetServerTelemetry(
      id: profile.id,
      profileName: profile.name,
      displayAddress: profile.activeDisplayAddress,
      engine: profile.engine,
      isSelected: isSelected,
      isMonitoringEnabled: true,
      health: .connecting,
      isConnected: false,
      downloadSpeed: 0,
      uploadSpeed: 0,
      activeTorrentCount: 0,
      totalTorrentCount: 0,
      errorTorrentCount: 0,
      isPTSafe: nil,
      unsafeProtocols: [],
      lastErrorMessage: nil,
      lastUpdatedAt: nil
    )
  }
}

/// Low-churn server connection counts for sidebar "All Servers" badge display.
public struct FleetConnectionCounts: Equatable, Sendable {
  /// Number of connected servers.
  public let connectedServerCount: Int
  /// Total number of configured server profiles.
  public let totalServerCount: Int
  /// Number of servers that are actively monitored (selected or opt-in background).
  public let monitoredServerCount: Int

  /// Empty connection counts.
  public static let empty = FleetConnectionCounts(
    connectedServerCount: 0,
    totalServerCount: 0,
    monitoredServerCount: 0
  )

  /// Creates a `FleetConnectionCounts`.
  public init(
    connectedServerCount: Int,
    totalServerCount: Int,
    monitoredServerCount: Int
  ) {
    self.connectedServerCount = max(0, connectedServerCount)
    self.totalServerCount = max(0, totalServerCount)
    self.monitoredServerCount = max(0, monitoredServerCount)
  }
}

/// Saturating aggregate telemetry across all servers in the fleet.
public struct FleetAggregateSummary: Equatable, Sendable {
  /// Combined download speed across connected servers in bytes per second.
  public let totalDownloadSpeed: Int64
  /// Combined upload speed across connected servers in bytes per second.
  public let totalUploadSpeed: Int64
  /// Combined torrent count across connected servers.
  public let totalTorrentCount: Int
  /// Combined active torrent count across connected servers.
  public let activeTorrentCount: Int
  /// Combined torrent error count across connected servers.
  public let errorTorrentCount: Int
  /// Number of connected servers.
  public let connectedServerCount: Int
  /// Number of servers that are actively monitored (selected or opt-in background).
  public let monitoredServerCount: Int
  /// Total number of configured server profiles.
  public let totalServerCount: Int
  /// Number of connected servers with `isPTSafe == false`.
  public let unsafeServerCount: Int
  /// Number of monitored servers currently in `.error` state.
  public let offlineServerCount: Int

  /// Empty aggregate summary.
  public static let empty = FleetAggregateSummary(
    totalDownloadSpeed: 0,
    totalUploadSpeed: 0,
    totalTorrentCount: 0,
    activeTorrentCount: 0,
    errorTorrentCount: 0,
    connectedServerCount: 0,
    monitoredServerCount: 0,
    totalServerCount: 0,
    unsafeServerCount: 0,
    offlineServerCount: 0
  )

  /// Aggregates `snapshots` using saturating arithmetic.
  public static func aggregate(from snapshots: [FleetServerSnapshot]) -> FleetAggregateSummary {
    aggregate(from: snapshots.map(FleetServerTelemetry.init(snapshot:)))
  }

  /// Aggregates `telemetry` using saturating arithmetic without allocating torrent summaries.
  public static func aggregate(from telemetry: [FleetServerTelemetry]) -> FleetAggregateSummary {
    guard !telemetry.isEmpty else { return .empty }

    var downloadSpeed: Int64 = 0
    var uploadSpeed: Int64 = 0
    var totalTorrents = 0
    var activeTorrents = 0
    var errorTorrents = 0
    var connectedServers = 0
    var monitoredServers = 0
    var unsafeServers = 0
    var offlineServers = 0

    for item in telemetry {
      if item.isSelected || item.isMonitoringEnabled {
        monitoredServers = saturatingAdd(monitoredServers, 1)
      }
      if item.isConnected {
        connectedServers = saturatingAdd(connectedServers, 1)
        downloadSpeed = saturatingAdd(downloadSpeed, max(0, item.downloadSpeed))
        uploadSpeed = saturatingAdd(uploadSpeed, max(0, item.uploadSpeed))
        totalTorrents = saturatingAdd(totalTorrents, max(0, item.totalTorrentCount))
        activeTorrents = saturatingAdd(activeTorrents, max(0, item.activeTorrentCount))
        errorTorrents = saturatingAdd(errorTorrents, max(0, item.errorTorrentCount))
        if item.isPTSafe == false {
          unsafeServers = saturatingAdd(unsafeServers, 1)
        }
      } else if item.health == .error {
        offlineServers = saturatingAdd(offlineServers, 1)
      }
    }

    return FleetAggregateSummary(
      totalDownloadSpeed: downloadSpeed,
      totalUploadSpeed: uploadSpeed,
      totalTorrentCount: totalTorrents,
      activeTorrentCount: activeTorrents,
      errorTorrentCount: errorTorrents,
      connectedServerCount: connectedServers,
      monitoredServerCount: monitoredServers,
      totalServerCount: telemetry.count,
      unsafeServerCount: unsafeServers,
      offlineServerCount: offlineServers
    )
  }

  private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let result = lhs.addingReportingOverflow(rhs)
    return result.overflow ? Int64.max : result.partialValue
  }

  private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
    let result = lhs.addingReportingOverflow(rhs)
    return result.overflow ? Int.max : result.partialValue
  }
}

/// Primary field matched by a cross-server fleet search query.
public enum FleetSearchMatchedField: Equatable, Hashable, Sendable {
  /// Matched the torrent's display name.
  case name
  /// Matched one of the torrent's normalized tracker hostnames.
  case tracker
  /// Matched one of the torrent's labels.
  case label
  /// Matched the torrent's redacted error message.
  case error
}

/// Single ranked torrent hit returned by `FleetSearchEngine`.
public struct FleetSearchMatch: Identifiable, Equatable, Hashable, Sendable {
  /// Stable identifier combining server profile ID and torrent identity key.
  public let id: String
  /// Server profile ID owning this torrent.
  public let profileID: UUID
  /// Server profile display name.
  public let profileName: String
  /// Compact torrent summary.
  public let torrent: FleetTorrentSummary
  /// Highest-priority field matched by the query.
  public let matchedField: FleetSearchMatchedField
  /// Deterministic relevance score (higher is more relevant).
  public let score: Int

  /// Creates a `FleetSearchMatch`.
  public init(
    profileID: UUID,
    profileName: String,
    torrent: FleetTorrentSummary,
    matchedField: FleetSearchMatchedField,
    score: Int
  ) {
    self.id = "\(profileID.uuidString)::\(torrent.stableIdentityKey)"
    self.profileID = profileID
    self.profileName = SensitiveTextRedactor.redactSensitiveText(profileName)
    self.torrent = torrent
    self.matchedField = matchedField
    self.score = score
  }
}

/// Stateless, locale-safe cross-server search engine over `FleetServerSnapshot` summaries.
public enum FleetSearchEngine: Sendable {
  /// Folds `text` using case-, diacritic-, and width-insensitive comparison for `locale`.
  public static func fold(_ text: String, locale: Locale = .current) -> String {
    text.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: locale
    )
  }

  /// Searches torrent summaries across `snapshots` using multi-token AND matching.
  public static func search(
    query: String,
    in snapshots: [FleetServerSnapshot],
    serverFilterID: UUID? = nil,
    errorsOnly: Bool = false,
    limit: Int = 100,
    locale: Locale = .current
  ) -> [FleetSearchMatch] {
    guard limit > 0, !Task.isCancelled else { return [] }

    let tokens =
      query
      .components(separatedBy: .whitespacesAndNewlines)
      .map { fold($0.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale) }
      .filter { !$0.isEmpty }

    func scan(useHeap: Bool) throws -> [FleetSearchMatch] {
      var heap = BoundedMatchHeap(capacity: limit)
      var buckets: [[SearchCandidate]] = []
      if !useHeap {
        buckets = Array(repeating: [], count: tokens.isEmpty ? 4 : 1)
      }
      var scanned = 0
      for snapshot in snapshots {
        if let serverFilterID, snapshot.id != serverFilterID { continue }
        let redactedProfileName = SensitiveTextRedactor.redactSensitiveText(snapshot.profileName)
        let profileIDString = snapshot.id.uuidString
        for torrent in snapshot.torrentSummaries {
          if scanned & 1023 == 0 && Task.isCancelled { return [] }
          scanned &+= 1
          if errorsOnly && !torrent.hasError { continue }
          let field: FleetSearchMatchedField
          let score: Int
          if tokens.isEmpty {
            score = (torrent.hasError ? 200 : 0) + (torrent.isActive ? 100 : 0)
            if let worst = heap.worstScoreIfFull, score < worst { continue }
            field = torrent.hasError ? .error : .name
          } else {
            guard let hit = evaluate(torrent: torrent, tokens: tokens, locale: locale) else {
              continue
            }
            (field, score) = hit
          }
          let candidate = SearchCandidate(
            scanIndex: scanned,
            profileID: snapshot.id,
            profileIDString: profileIDString,
            profileName: redactedProfileName,
            torrent: torrent,
            matchedField: field,
            score: score
          )
          if useHeap {
            try heap.insert(candidate)
          } else {
            buckets[tokens.isEmpty ? score / 100 : 0].append(candidate)
          }
        }
      }

      guard !Task.isCancelled else { return [] }
      if useHeap { return try heap.sortedMatches() }

      // Replay the original stable sort, including the separate empty-query score buckets.
      var matches: [FleetSearchMatch] = []
      for index in buckets.indices.reversed() where matches.count < limit {
        try buckets[index].sort {
          try Task.checkCancellation()
          return try ranksBefore($0, $1, forHeap: false)
        }
        matches += buckets[index].prefix(limit - matches.count).map { $0.toMatch() }
      }
      return matches
    }

    do {
      return try scan(useHeap: true)
    } catch SearchError.inconsistentOrder {
      return (try? scan(useHeap: false)) ?? []
    } catch {
      return []
    }
  }

  private enum SearchError: Error {
    case inconsistentOrder
  }

  private struct SearchCandidate {
    let scanIndex: Int
    let profileID: UUID
    let profileIDString: String
    let profileName: String
    let torrent: FleetTorrentSummary
    let matchedField: FleetSearchMatchedField
    let score: Int

    var matchID: String {
      "\(profileIDString)::\(torrent.stableIdentityKey)"
    }

    func toMatch() -> FleetSearchMatch {
      FleetSearchMatch(
        profileID: profileID,
        profileName: profileName,
        torrent: torrent,
        matchedField: matchedField,
        score: score
      )
    }
  }

  private static func ranksBefore(
    _ lhs: SearchCandidate, _ rhs: SearchCandidate, forHeap: Bool = true
  ) throws -> Bool {
    func compare(_ left: String, _ right: String) throws -> ComparisonResult {
      let order = left.localizedStandardCompare(right)
      // Some accent/width combinations compare descending in both directions.
      // A heap cannot preserve the stable sort's output without a strict ordering.
      if forHeap && order == .orderedDescending
        && right.localizedStandardCompare(left) != .orderedAscending
      {
        throw SearchError.inconsistentOrder
      }
      return order
    }

    if lhs.score != rhs.score {
      return lhs.score > rhs.score
    }
    if lhs.torrent.isActive != rhs.torrent.isActive {
      return lhs.torrent.isActive && !rhs.torrent.isActive
    }
    let nameOrder = try compare(lhs.torrent.name, rhs.torrent.name)
    if nameOrder != .orderedSame {
      return nameOrder == .orderedAscending
    }
    let serverOrder = try compare(lhs.profileName, rhs.profileName)
    if serverOrder != .orderedSame {
      return serverOrder == .orderedAscending
    }
    // Transmission rows sharing a hash can tie even on match ID. Preserve stable sort order.
    let leftID = lhs.matchID
    let rightID = rhs.matchID
    return forHeap && leftID == rightID ? lhs.scanIndex < rhs.scanIndex : leftID < rightID
  }

  /// Bounded binary heap keeping the worst-ranked candidate at index 0 for O(N log K) top-K.
  private struct BoundedMatchHeap {
    private let capacity: Int
    private var items: [SearchCandidate] = []

    init(capacity: Int) {
      self.capacity = capacity
      self.items.reserveCapacity(min(capacity, 256))
    }

    var worstScoreIfFull: Int? {
      guard items.count >= capacity, let worst = items.first else { return nil }
      return worst.score
    }

    mutating func insert(_ candidate: SearchCandidate) throws {
      guard capacity > 0 else { return }
      if items.count < capacity {
        items.append(candidate)
        try siftUp(from: items.count - 1)
      } else if try ranksBefore(candidate, items[0]) {
        items[0] = candidate
        try siftDown(from: 0)
      }
    }

    func sortedMatches() throws -> [FleetSearchMatch] {
      try items.sorted { try ranksBefore($0, $1) }.map { $0.toMatch() }
    }

    private mutating func siftUp(from index: Int) throws {
      var child = index
      while child > 0 {
        let parent = (child - 1) / 2
        // Maintain worst-ranked element at the root.
        guard try ranksBefore(items[parent], items[child]) else {
          break
        }
        items.swapAt(parent, child)
        child = parent
      }
    }

    private mutating func siftDown(from index: Int) throws {
      var parent = index
      let count = items.count
      while true {
        let left = 2 * parent + 1
        let right = left + 1
        var worst = parent
        if left < count, try ranksBefore(items[worst], items[left]) {
          worst = left
        }
        if right < count, try ranksBefore(items[worst], items[right]) {
          worst = right
        }
        if worst == parent {
          break
        }
        items.swapAt(parent, worst)
        parent = worst
      }
    }
  }

  private static func evaluate(
    torrent: FleetTorrentSummary,
    tokens: [String],
    locale: Locale
  ) -> (field: FleetSearchMatchedField, score: Int)? {
    let lowerName = fold(torrent.name, locale: locale)
    var lowerHosts: [String]?
    var lowerLabels: [String]?
    var lowerError: String?

    var totalScore = 0
    var primaryField: FleetSearchMatchedField?

    for token in tokens {
      var tokenScore = 0
      var tokenField: FleetSearchMatchedField?

      if lowerName == token {
        tokenScore = 1000
        tokenField = .name
      } else if lowerName.hasPrefix(token) {
        tokenScore = 800
        tokenField = .name
      } else if lowerName.contains(token) {
        tokenScore = 600
        tokenField = .name
      } else {
        let hosts = lowerHosts ?? torrent.allTrackerHosts.map { fold($0, locale: locale) }
        lowerHosts = hosts
        if hosts.contains(where: { $0 == token || $0.contains(token) }) {
          tokenScore = 400
          tokenField = .tracker
        } else {
          let labels = lowerLabels ?? torrent.labels.map { fold($0, locale: locale) }
          lowerLabels = labels
          if labels.contains(where: { $0 == token || $0.contains(token) }) {
            tokenScore = 300
            tokenField = .label
          } else {
            let errorText =
              lowerError ?? (torrent.redactedErrorMessage.map { fold($0, locale: locale) } ?? "")
            lowerError = errorText
            if !errorText.isEmpty && errorText.contains(token) {
              tokenScore = 200
              tokenField = .error
            }
          }
        }
      }

      guard let matchedTokenField = tokenField else {
        return nil
      }
      totalScore += tokenScore
      if let existingField = primaryField {
        if priority(of: matchedTokenField) < priority(of: existingField) {
          primaryField = matchedTokenField
        }
      } else {
        primaryField = matchedTokenField
      }
    }

    guard let finalField = primaryField else { return nil }
    return (finalField, totalScore)
  }

  private static func priority(of field: FleetSearchMatchedField) -> Int {
    switch field {
    case .name: return 0
    case .tracker: return 1
    case .label: return 2
    case .error: return 3
    }
  }
}
