import Foundation

/// Action requested for daemon Turtle Mode (Alt-Speed) automation.
public enum AutomationTurtleAction: String, Codable, Equatable, Sendable {
  /// Enable Turtle Mode after validating non-zero caps.
  case enable
  /// Disable Turtle Mode.
  case disable
  /// Toggle Turtle Mode based on current daemon state.
  case toggle
}

/// Errors thrown by `PurePTAutomationService` with all sensitive secrets redacted.
public enum PurePTAutomationError: LocalizedError, Equatable, Sendable {
  /// Underlying `PurePTStore` lookup or credential failure.
  case storeError(PurePTStoreError)
  /// Daemon RPC request failed.
  case rpcFailed(serverName: String, detail: String)
  /// PT Safe Mode could not disable peer discovery protocols before resuming/adding.
  case ptSafeModeBlocked(serverName: String, unsafeProtocols: [String])
  /// Turtle Mode caps must be at least 1 KB/s before enabling.
  case invalidTurtleModeLimits
  /// Caller supplied invalid or missing arguments.
  case invalidArguments(String)
  /// Referenced local `.torrent` file does not exist.
  case fileNotFound(String)
  /// Local `.torrent` file could not be parsed.
  case invalidTorrentFile(String)
  /// Re-announce operation was rejected by rate limiting.
  case rateLimited(retryAfterSeconds: Int)

  /// Localized human-readable error message with passkeys and credentials redacted.
  public var errorDescription: String? {
    let raw: String
    switch self {
    case .storeError(let error):
      raw = error.errorDescription ?? error.localizedDescription
    case .rpcFailed(let serverName, let detail):
      raw = "Could not reach \(serverName): \(detail)"
    case .ptSafeModeBlocked(let serverName, let unsafeProtocols):
      let list = unsafeProtocols.isEmpty ? "DHT, PEX, LPD" : unsafeProtocols.joined(separator: ", ")
      raw = "Blocked operation on \(serverName) because PT Safe Mode could not disable \(list)."
    case .invalidTurtleModeLimits:
      raw = "Set Turtle Mode download and upload caps to at least 1 KB/s before enabling."
    case .invalidArguments(let detail):
      raw = detail
    case .fileNotFound(let path):
      raw = "Torrent file not found: \(path)"
    case .invalidTorrentFile(let detail):
      raw = "Invalid .torrent file: \(detail)"
    case .rateLimited(let retryAfterSeconds):
      raw = "Re-announce rate limited; retry after \(retryAfterSeconds)s."
    }
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }
}

/// Per-torrent cooldown and batch size guard preventing tracker re-announce hammering.
public actor ReannounceRateLimiter {
  private struct Key: Hashable {
    let profileID: UUID
    let torrentID: TorrentID

    var storageKey: String {
      "\(profileID.uuidString):\(torrentID.rawValue)"
    }

    init(profileID: UUID, torrentID: TorrentID) {
      self.profileID = profileID
      self.torrentID = torrentID
    }

    init?(storageKey: String) {
      guard let sep = storageKey.firstIndex(of: ":") else { return nil }
      let uuidPart = String(storageKey[..<sep])
      let idPart = String(storageKey[storageKey.index(after: sep)...])
      guard let profileID = UUID(uuidString: uuidPart),
        let torrentID = TorrentID(validating: idPart)
      else {
        return nil
      }
      self.profileID = profileID
      self.torrentID = torrentID
    }
  }

  /// Minimum cooldown seconds required between re-announces of the same torrent.
  public let cooldownSeconds: TimeInterval
  /// Maximum number of torrents allowed in a single re-announce batch.
  public let maxBatchSize: Int

  private static let maxFutureClockSkewSeconds: TimeInterval = 5
  private static let maxCooldownSeconds: TimeInterval = 86_400

  private let defaultsBox: UserDefaultsBox?
  private let persistenceKey: String
  private var lastReannounceByKey: [Key: Date] = [:]

  /// Creates a rate limiter with the specified cooldown, batch cap, and optional persistence.
  public init(
    cooldownSeconds: TimeInterval = 60,
    maxBatchSize: Int = 100,
    userDefaultsBox: UserDefaultsBox? = nil,
    persistenceKey: String = AppPersistenceKeys.reannounceCooldowns
  ) {
    self.cooldownSeconds =
      cooldownSeconds.isFinite
      ? min(max(0, cooldownSeconds), Self.maxCooldownSeconds)
      : 60
    self.maxBatchSize = max(1, maxBatchSize)
    self.defaultsBox = userDefaultsBox
    self.persistenceKey = persistenceKey
  }

  /// Partitions unique `torrentIDs` into allowed IDs and cooldown-skipped IDs.
  public func partitionAllowed(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date = Date()
  ) -> (allowed: [TorrentID], skipped: [(id: TorrentID, retryAfterSeconds: Int)]) {
    hydrateAndPrune(now: now)

    var seen = Set<TorrentID>()
    var allowed: [TorrentID] = []
    var skipped: [(id: TorrentID, retryAfterSeconds: Int)] = []

    for torrentID in torrentIDs {
      guard seen.insert(torrentID).inserted else { continue }
      let key = Key(profileID: profileID, torrentID: torrentID)
      if cooldownSeconds > 0, let lastDate = lastReannounceByKey[key] {
        let elapsed = now.timeIntervalSince(lastDate)
        if elapsed >= -Self.maxFutureClockSkewSeconds && elapsed < cooldownSeconds {
          let boundedElapsed = max(0, elapsed)
          let remainingDouble = min(cooldownSeconds, max(1, ceil(cooldownSeconds - boundedElapsed)))
          let remaining = max(1, Int(remainingDouble))
          skipped.append((id: torrentID, retryAfterSeconds: remaining))
          continue
        }
      }
      allowed.append(torrentID)
    }
    return (allowed, skipped)
  }

  /// Records successful re-announce timestamps for `torrentIDs`.
  public func recordReannounce(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date = Date()
  ) {
    hydrateAndPrune(now: now)
    for torrentID in torrentIDs {
      lastReannounceByKey[Key(profileID: profileID, torrentID: torrentID)] = now
    }
    persistToDefaults()
  }

  private func hydrateAndPrune(now: Date) {
    var sawMalformedPersistedEntry = false
    if let defaults = defaultsBox?.defaults,
      let rawObject = defaults.object(forKey: persistenceKey)
    {
      if let raw = rawObject as? [String: Any] {
        for (rawKey, rawValue) in raw {
          guard let key = Key(storageKey: rawKey) else {
            sawMalformedPersistedEntry = true
            continue
          }
          if let number = rawValue as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            sawMalformedPersistedEntry = true
            continue
          }
          guard let timestamp = (rawValue as? NSNumber)?.doubleValue, timestamp.isFinite else {
            sawMalformedPersistedEntry = true
            continue
          }
          let persistedDate = Date(timeIntervalSince1970: timestamp)
          if let existing = lastReannounceByKey[key] {
            if persistedDate > existing {
              lastReannounceByKey[key] = persistedDate
            }
          } else {
            lastReannounceByKey[key] = persistedDate
          }
        }
      } else {
        sawMalformedPersistedEntry = true
      }
    }

    guard cooldownSeconds > 0 else {
      if !lastReannounceByKey.isEmpty || sawMalformedPersistedEntry {
        lastReannounceByKey.removeAll()
        persistToDefaults()
      }
      return
    }

    let previousCount = lastReannounceByKey.count
    lastReannounceByKey = lastReannounceByKey.filter { _, lastDate in
      let elapsed = now.timeIntervalSince(lastDate)
      return elapsed >= -Self.maxFutureClockSkewSeconds && elapsed < cooldownSeconds
    }
    if lastReannounceByKey.count != previousCount || sawMalformedPersistedEntry {
      persistToDefaults()
    }
  }

  private func persistToDefaults() {
    guard let defaults = defaultsBox?.defaults else { return }
    if lastReannounceByKey.isEmpty {
      defaults.removeObject(forKey: persistenceKey)
      return
    }
    var payload: [String: Double] = [:]
    payload.reserveCapacity(lastReannounceByKey.count)
    for (key, date) in lastReannounceByKey {
      payload[key.storageKey] = date.timeIntervalSince1970
    }
    defaults.set(payload, forKey: persistenceKey)
  }
}

/// Privacy-safe server profile summary omitting usernames, passwords, and Keychain data.
public struct RedactedServerSummary: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let id: UUID
  /// Redacted display name of the server profile.
  public let name: String
  /// Daemon engine kind (`transmission` or `qbittorrent`).
  public let engine: EngineKind
  /// Formatted `host:port` address.
  public let address: String
  /// Whether HTTPS is enabled.
  public let useHTTPS: Bool
  /// Whether the host targets local loopback.
  public let isLocal: Bool
  /// Whether this profile is currently selected.
  public let isActive: Bool
  /// Whether background fleet monitoring is enabled.
  public let fleetMonitoringEnabled: Bool

  /// Creates a redacted server summary.
  public init(
    id: UUID,
    name: String,
    engine: EngineKind,
    address: String,
    useHTTPS: Bool,
    isLocal: Bool,
    isActive: Bool,
    fleetMonitoringEnabled: Bool
  ) {
    self.id = id
    self.name = SensitiveTextRedactor.redactSensitiveText(name)
    self.engine = engine
    self.address = SensitiveTextRedactor.redactSensitiveText(address)
    self.useHTTPS = useHTTPS
    self.isLocal = isLocal
    self.isActive = isActive
    self.fleetMonitoringEnabled = fleetMonitoringEnabled
  }
}

/// Redacted global transfer, PT Safe Mode, Turtle Mode, and H&R summary for a server.
public struct RedactedStatusReport: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Daemon engine kind.
  public let engine: EngineKind
  /// Whether DHT, PEX, and LPD are all disabled.
  public let isPTSafe: Bool
  /// Names of any enabled unsafe peer discovery protocols.
  public let unsafeProtocols: [String]
  /// Whether Turtle Mode is currently active.
  public let isTurtleModeEnabled: Bool
  /// Configured Turtle Mode download limit in KB/s.
  public let altSpeedDownKBps: Int
  /// Configured Turtle Mode upload limit in KB/s.
  public let altSpeedUpKBps: Int
  /// Current aggregate upload speed in bytes/sec.
  public let uploadSpeedBytesPerSecond: Int64
  /// Current aggregate download speed in bytes/sec.
  public let downloadSpeedBytesPerSecond: Int64
  /// Count of currently active torrents.
  public let activeTorrentCount: Int
  /// Count of seeding or queued-to-seed torrents.
  public let seedingTorrentCount: Int
  /// Count of paused torrents.
  public let pausedTorrentCount: Int
  /// Total torrent count.
  public let totalTorrentCount: Int
  /// Count of torrents reporting errors.
  public let errorTorrentCount: Int
  /// Count of torrents under active H&R protection.
  public let protectedHitAndRunCount: Int
  /// Closest H&R countdown timers sorted ascending by remaining time.
  public let topHitAndRunTimers: [WidgetHitAndRunTimer]
}

/// Filter parameters for querying torrents via `PurePTAutomationService`.
public struct TorrentListFilter: Equatable, Sendable {
  /// Normalized tracker host substring/exact filter.
  public let tracker: String?
  /// Status filter (`all`, `active`, `downloading`, `seeding`, `paused`, `verifying`, `error`).
  public let status: String?
  /// Optional filter matching torrents with (`true`) or without (`false`) errors.
  public let hasError: Bool?
  /// Optional H&R status filter (`protected`, `satisfied`, `pending`, `not_applicable`).
  public let hitAndRunStatus: String?
  /// Minimum total torrent size in bytes.
  public let minSizeBytes: Int64?
  /// Maximum total torrent size in bytes.
  public let maxSizeBytes: Int64?
  /// Case-insensitive substring search against torrent name, labels, or tracker hosts.
  public let search: String?
  /// Maximum number of torrents to return (clamped to `1...500`).
  public let limit: Int

  /// Creates a `TorrentListFilter`.
  public init(
    tracker: String? = nil,
    status: String? = nil,
    hasError: Bool? = nil,
    hitAndRunStatus: String? = nil,
    minSizeBytes: Int64? = nil,
    maxSizeBytes: Int64? = nil,
    search: String? = nil,
    limit: Int = 100
  ) {
    self.tracker = tracker
    self.status = status
    self.hasError = hasError
    self.hitAndRunStatus = hitAndRunStatus
    self.minSizeBytes = minSizeBytes
    self.maxSizeBytes = maxSizeBytes
    self.search = search
    self.limit = min(max(1, limit), 500)
  }
}

/// Redacted per-torrent summary safe for MCP, CLI, and external companion output.
public struct RedactedTorrentSummary: Codable, Equatable, Sendable {
  /// Canonical hash-based torrent ID string.
  public let id: String
  /// Redacted torrent name.
  public let name: String
  /// Normalized status tag (`seeding`, `downloading`, `paused`, `verifying`, `queued`).
  public let status: String
  /// Completion fraction in `0...1`.
  public let progress: Double
  /// Total size in bytes.
  public let totalSizeBytes: Int64
  /// Current upload speed in bytes/sec.
  public let uploadRateBytesPerSecond: Int64
  /// Current download speed in bytes/sec.
  public let downloadRateBytesPerSecond: Int64
  /// Finite share ratio (`0` when infinite/NaN; see `isInfiniteRatio`).
  public let uploadRatio: Double
  /// True when upload ratio is infinite (`uploaded > 0` with `0` downloaded).
  public let isInfiniteRatio: Bool
  /// Cumulative seeding duration in seconds.
  public let secondsSeeding: Int64
  /// Estimated remaining seconds (`-1` when unavailable).
  public let etaSeconds: Int64
  /// Normalized tracker hosts without scheme, path, or passkeys.
  public let trackerHosts: [String]
  /// Normalized labels attached to the torrent.
  public let labels: [String]
  /// Whether the torrent has an active local or tracker error.
  public let hasError: Bool
  /// Redacted error message, if any.
  public let errorMessage: String?
  /// Evaluated H&R status (`protected`, `satisfied`, `pending_completion`, `not_applicable`).
  public let hitAndRunStatus: String
  /// Whether H&R protection currently blocks pausing/removal.
  public let isHitAndRunProtected: Bool
  /// Redacted summary of remaining H&R obligation.
  public let hitAndRunRemainingSummary: String
  /// Whether the torrent has the BitTorrent private flag set.
  public let isPrivate: Bool
}

/// Paginated redacted torrent list response.
public struct RedactedTorrentListReport: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Total torrents matching the filter before `limit` truncation.
  public let totalMatchingCount: Int
  /// Number of torrents included in `torrents`.
  public let returnedCount: Int
  /// True when `totalMatchingCount > returnedCount`.
  public let truncated: Bool
  /// Matching redacted torrent summaries.
  public let torrents: [RedactedTorrentSummary]
}

/// Redacted error diagnosis for a single torrent matched against `TrackerErrorDictionary`.
public struct RedactedTorrentErrorDiagnosis: Codable, Equatable, Sendable {
  /// Canonical torrent identifier string.
  public let torrentID: String
  /// Redacted torrent name.
  public let torrentName: String
  /// Normalized tracker hosts.
  public let trackerHosts: [String]
  /// Passkey-redacted error message from the daemon or tracker.
  public let redactedErrorMessage: String
  /// Matched `TrackerErrorDictionary` entry ID, if recognized.
  public let matchedEntryID: String?
  /// Semantic error category tag, if recognized.
  public let category: String?
  /// Localized diagnosis title, if recognized.
  public let title: String?
  /// Localized diagnosis explanation, if recognized.
  public let explanation: String?
  /// Localized recommended action, if recognized.
  public let recommendedAction: String?
}

/// Error diagnosis report across errored or requested torrents on a server.
public struct RedactedErrorDiagnosisReport: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Number of diagnosed errored torrents.
  public let errorCount: Int
  /// Per-torrent redacted diagnoses.
  public let diagnoses: [RedactedTorrentErrorDiagnosis]
}

/// Redacted disk space reclamation candidate derived from `SeedingReclaimer`.
public struct RedactedReclaimCandidate: Codable, Equatable, Sendable {
  /// Canonical torrent identifier string.
  public let torrentID: String
  /// Redacted torrent name.
  public let torrentName: String
  /// Normalized primary tracker host, if available.
  public let trackerHost: String?
  /// Completed payload bytes reclaimable.
  public let reclaimableBytes: Int64
  /// Days since last activity, if known.
  public let inactiveDays: Double?
  /// Best tracker seeder count, if known.
  public let seederCount: Int?
  /// Finite share ratio (`0` when infinite; see `isInfiniteRatio`).
  public let ratio: Double
  /// True when share ratio is infinite.
  public let isInfiniteRatio: Bool
  /// Composite reclaim priority score in `0...100`.
  public let score: Double
  /// Number of cross-seed siblings sharing this payload group.
  public let crossSeedSiblingCount: Int
  /// True when a cross-seed sibling is protected by H&R rules.
  public let hasProtectedCrossSeedSibling: Bool
}

/// Redacted disk space reclamation report.
public struct RedactedReclaimReport: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Total candidates matching criteria (all H&R-protected torrents excluded).
  public let totalCandidates: Int
  /// Number of candidates returned after `limit`.
  public let returnedCount: Int
  /// Deduplicated total reclaimable bytes across all candidates.
  public let totalReclaimableBytes: Int64
  /// Count of torrents locked out by H&R protection.
  public let lockedHitAndRunCount: Int
  /// Total bytes locked by H&R protection.
  public let lockedHitAndRunBytes: Int64
  /// Ranked redacted candidates.
  public let candidates: [RedactedReclaimCandidate]
}

/// Cooldown entry describing a torrent skipped by `ReannounceRateLimiter`.
public struct RedactedSkippedCooldown: Codable, Equatable, Sendable {
  /// Canonical torrent identifier string.
  public let torrentID: String
  /// Seconds remaining before another re-announce is permitted.
  public let retryAfterSeconds: Int
}

/// Result of a rate-limited re-announce action.
public struct RedactedReannounceResult: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Canonical IDs that were re-announced.
  public let reannouncedIDs: [String]
  /// IDs skipped due to per-torrent cooldown.
  public let skippedCooldown: [RedactedSkippedCooldown]
  /// Requested IDs not found on the server.
  public let missingIDs: [String]
  /// Count of cooldown-eligible matched IDs omitted because the batch exceeded `maxBatchSize`.
  public let truncatedCount: Int
}

/// Verified Turtle Mode state after a read/toggle/set operation.
public struct RedactedTurtleModeResult: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Verified Turtle Mode enabled state.
  public let isEnabled: Bool
  /// Turtle Mode download limit in KB/s.
  public let altSpeedDownKBps: Int
  /// Turtle Mode upload limit in KB/s.
  public let altSpeedUpKBps: Int
}

/// Descriptor for an H&R-protected torrent blocked from external pausing.
public struct RedactedBlockedProtectedTorrent: Codable, Equatable, Sendable {
  /// Canonical torrent identifier string.
  public let torrentID: String
  /// Redacted torrent name.
  public let torrentName: String
  /// Remaining H&R seeding/ratio obligation summary.
  public let remainingSummary: String
}

/// Result of an H&R-guarded pause request.
public struct RedactedPauseResult: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Canonical IDs paused by this call.
  public let pausedIDs: [String]
  /// Canonical IDs that were already paused.
  public let alreadyPausedIDs: [String]
  /// H&R-protected torrents blocked from pausing by policy.
  public let blockedProtectedTorrents: [RedactedBlockedProtectedTorrent]
  /// Requested IDs not found on the server.
  public let missingIDs: [String]
  /// Whether `HitAndRunPolicy.allowExternalPauseOfProtected` is enabled.
  public let policyAllowsExternalProtectedPause: Bool
}

/// Result of adding a `.torrent` file or magnet URI via automation/CLI.
public struct RedactedAddTorrentResult: Codable, Equatable, Sendable {
  /// Server profile identifier.
  public let serverID: UUID
  /// Redacted server profile name.
  public let serverName: String
  /// Canonical torrent ID string if returned by the daemon.
  public let torrentID: String?
  /// Redacted torrent display name.
  public let torrentName: String
  /// Whether the daemon reported a duplicate torrent.
  public let isDuplicate: Bool
  /// Whether the torrent was added in a paused state.
  public let paused: Bool
  /// Whether PT Safe Mode was verified on the daemon before adding.
  public let ptSafeModeVerified: Bool
}

private actor AutomationBackendCache {
  private struct ConnectionFingerprint: Equatable {
    let connectionToken: String
    let rpcURL: URL?

    init(profile: ServerProfile) {
      self.connectionToken = profile.fleetConnectionToken
      self.rpcURL = profile.rpcURL
    }
  }

  private struct Entry {
    let fingerprint: ConnectionFingerprint
    let backend: any TorrentBackend
  }

  private var entries: [UUID: Entry] = [:]

  func backend(
    for profile: ServerProfile,
    validProfileIDs: Set<UUID>,
    factory: @Sendable (ServerProfile) -> any TorrentBackend
  ) -> any TorrentBackend {
    entries = entries.filter { validProfileIDs.contains($0.key) || $0.key == profile.id }
    let fingerprint = ConnectionFingerprint(profile: profile)
    if let existing = entries[profile.id], existing.fingerprint == fingerprint {
      return existing.backend
    }
    let created = factory(profile)
    entries[profile.id] = Entry(fingerprint: fingerprint, backend: created)
    return created
  }
}

/// Headless-safe shared business logic backing `purept-mcp` and `purept` CLI.
public struct PurePTAutomationService: Sendable {
  private let store: PurePTStore
  private let backendFactory: @Sendable (ServerProfile) -> any TorrentBackend
  private let backendCache: AutomationBackendCache
  private let rateLimiter: ReannounceRateLimiter
  private let errorDictionary: TrackerErrorDictionary
  private let nowProvider: @Sendable () -> Date

  /// Creates an automation service with injectable store, backend factory, and rate limiter.
  public init(
    store: PurePTStore = PurePTStore.makeSharedAppStore(),
    backendFactory: @escaping @Sendable (ServerProfile) -> any TorrentBackend = {
      TorrentBackendFactory.makeBackend(profile: $0)
    },
    rateLimiter: ReannounceRateLimiter? = nil,
    errorDictionary: TrackerErrorDictionary = .shared,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.store = store
    self.backendFactory = backendFactory
    self.backendCache = AutomationBackendCache()
    self.rateLimiter =
      rateLimiter ?? ReannounceRateLimiter(userDefaultsBox: store.userDefaultsBox)
    self.errorDictionary = errorDictionary
    self.nowProvider = nowProvider
  }

  /// Lists configured server profiles without exposing credentials or secrets.
  public func listServers() -> [RedactedServerSummary] {
    let profiles = store.loadStoredProfiles()
    let activeID = store.activeProfileID(in: profiles)
    return profiles.map { profile in
      RedactedServerSummary(
        id: profile.id,
        name: profile.name,
        engine: profile.engine,
        address: profile.displayAddress,
        useHTTPS: profile.useHTTPS,
        isLocal: profile.isLocal,
        isActive: profile.id == activeID,
        fleetMonitoringEnabled: profile.fleetMonitoringEnabled
      )
    }
  }

  /// Fetches live daemon status, PT Safe status, Turtle Mode state, and H&R timers.
  public func getStatus(server: String? = nil) async throws -> RedactedStatusReport {
    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)

    // Sequential RPC calls ensure HTTP 409 / SID session negotiation coalesces cleanly.
    let (config, stats, torrents) = try await performRPC(profile: profile) {
      let fetchedConfig = try await backend.getSession()
      let fetchedStats = try await backend.getSessionStats()
      let fetchedTorrents = try await backend.getTorrents()
      return (fetchedConfig, fetchedStats, fetchedTorrents)
    }

    let policy = store.loadHitAndRunPolicy()
    let snapshot = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: stats,
      sessionConfig: config,
      torrents: torrents,
      hitAndRunPolicy: policy,
      isConnected: true,
      now: nowProvider()
    )

    return RedactedStatusReport(
      serverID: profile.id,
      serverName: snapshot.serverName,
      engine: profile.engine,
      isPTSafe: snapshot.isPTSafe,
      unsafeProtocols: snapshot.unsafeProtocols,
      isTurtleModeEnabled: snapshot.isTurtleModeEnabled,
      altSpeedDownKBps: config.altSpeedDown,
      altSpeedUpKBps: config.altSpeedUp,
      uploadSpeedBytesPerSecond: snapshot.uploadSpeedBytesPerSecond,
      downloadSpeedBytesPerSecond: snapshot.downloadSpeedBytesPerSecond,
      activeTorrentCount: snapshot.activeTorrentCount,
      seedingTorrentCount: snapshot.seedingTorrentCount,
      pausedTorrentCount: snapshot.pausedTorrentCount,
      totalTorrentCount: snapshot.totalTorrentCount,
      errorTorrentCount: snapshot.errorTorrentCount,
      protectedHitAndRunCount: snapshot.protectedHitAndRunCount,
      topHitAndRunTimers: snapshot.topHitAndRunTimers
    )
  }

  /// Lists torrents matching `filter` with all names, errors, and tracker hosts redacted.
  public func listTorrents(
    server: String? = nil,
    filter: TorrentListFilter = TorrentListFilter()
  ) async throws -> RedactedTorrentListReport {
    let normalizedStatus = try Self.parseStatusFilter(filter.status)
    let normalizedHNR = try Self.parseHitAndRunFilter(filter.hitAndRunStatus)
    let trackerFilter = filter.tracker.flatMap { raw -> String? in
      let normalized = TrackerHitAndRunOverride.normalizeHost(raw)
      if !normalized.isEmpty { return normalized }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return trimmed.isEmpty ? nil : trimmed
    }
    let searchFilter = filter.search?.trimmingCharacters(in: .whitespacesAndNewlines)

    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let torrents = try await performRPC(profile: profile) {
      try await backend.getTorrents()
    }
    let policy = store.loadHitAndRunPolicy()

    var matched: [RedactedTorrentSummary] = []
    for torrent in torrents {
      let evaluation = policy.evaluate(for: torrent)
      if let normalizedStatus,
        !Self.matchesStatusFilter(torrent, evaluation: evaluation, filter: normalizedStatus)
      {
        continue
      }
      if let hasError = filter.hasError, torrent.hasError != hasError {
        continue
      }
      if let normalizedHNR, evaluation.status != normalizedHNR {
        continue
      }
      if let minSize = filter.minSizeBytes, torrent.totalSize < minSize {
        continue
      }
      if let maxSize = filter.maxSizeBytes, torrent.totalSize > maxSize {
        continue
      }
      if let trackerFilter {
        let hostMatch = torrent.allTrackerHosts.contains {
          $0.caseInsensitiveCompare(trackerFilter) == .orderedSame
            || $0.localizedCaseInsensitiveContains(trackerFilter)
        }
        if !hostMatch { continue }
      }
      if let searchFilter, !searchFilter.isEmpty {
        let matchesName = torrent.name.localizedCaseInsensitiveContains(searchFilter)
        let matchesLabel = torrent.labels.contains {
          $0.localizedCaseInsensitiveContains(searchFilter)
        }
        let matchesHost = torrent.allTrackerHosts.contains {
          $0.localizedCaseInsensitiveContains(searchFilter)
        }
        let matchesID = torrent.id.rawValue.localizedCaseInsensitiveContains(searchFilter)
        if !matchesName && !matchesLabel && !matchesHost && !matchesID {
          continue
        }
      }

      matched.append(Self.makeTorrentSummary(torrent, evaluation: evaluation))
    }

    let returned = Array(matched.prefix(filter.limit))
    return RedactedTorrentListReport(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      totalMatchingCount: matched.count,
      returnedCount: returned.count,
      truncated: matched.count > returned.count,
      torrents: returned
    )
  }

  /// Diagnoses tracker and local torrent errors offline via `TrackerErrorDictionary`.
  public func diagnoseErrors(
    server: String? = nil,
    torrentIDs: [String]? = nil,
    locale: String = L10n.currentLocale
  ) async throws -> RedactedErrorDiagnosisReport {
    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let torrents = try await performRPC(profile: profile) {
      try await backend.getTorrents()
    }

    let targetTorrents: [Torrent]
    if let torrentIDs, !torrentIDs.isEmpty {
      let resolved = Self.resolveTorrents(matching: torrentIDs, in: torrents)
      targetTorrents = resolved.matched.filter(\.hasError)
    } else {
      targetTorrents = torrents.filter(\.hasError)
    }

    let normalizedLocale = L10n.normalizeLocale(locale)
    let diagnoses = targetTorrents.map { torrent in
      let rawMessage =
        torrent.displayErrorMessage ?? L10n.string("Unknown error", locale: normalizedLocale)
      let redactedMessage = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      let matched = errorDictionary.diagnose(rawError: redactedMessage, locale: normalizedLocale)
      return RedactedTorrentErrorDiagnosis(
        torrentID: torrent.id.rawValue,
        torrentName: SensitiveTextRedactor.redactSensitiveText(torrent.name),
        trackerHosts: torrent.allTrackerHosts,
        redactedErrorMessage: matched?.redactedSourceMessage ?? redactedMessage,
        matchedEntryID: matched?.entryID,
        category: matched?.category,
        title: matched?.title,
        explanation: matched?.explanation,
        recommendedAction: matched?.action
      )
    }

    return RedactedErrorDiagnosisReport(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      errorCount: diagnoses.count,
      diagnoses: diagnoses
    )
  }

  /// Finds disk reclamation candidates using `SeedingReclaimer` while locking out H&R torrents.
  public func findReclaimableSeeds(
    server: String? = nil,
    criteria: ReclaimCriteria = ReclaimCriteria(),
    sortBy: ReclaimSortOption = .score,
    ascending: Bool = false,
    limit: Int = 50
  ) async throws -> RedactedReclaimReport {
    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let torrents = try await performRPC(profile: profile) {
      try await backend.getTorrents()
    }
    let policy = store.loadHitAndRunPolicy()
    let report = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: policy,
      criteria: criteria,
      now: nowProvider()
    )

    let clampedLimit = min(max(1, limit), 500)
    let sorted = report.sortedCandidates(by: sortBy, ascending: ascending)
    let returned = sorted.prefix(clampedLimit).map { candidate in
      let rawRatio = candidate.normalizedRatio
      let isInfinite = rawRatio.isInfinite
      let finiteRatio = rawRatio.isFinite ? rawRatio : 0
      return RedactedReclaimCandidate(
        torrentID: candidate.id.rawValue,
        torrentName: SensitiveTextRedactor.redactSensitiveText(candidate.torrent.name),
        trackerHost: candidate.displayTrackerHost,
        reclaimableBytes: candidate.reclaimableBytes,
        inactiveDays: candidate.inactiveDays.flatMap { $0.isFinite ? $0 : nil },
        seederCount: candidate.seederCount,
        ratio: finiteRatio,
        isInfiniteRatio: isInfinite,
        score: candidate.score.isFinite ? candidate.score : 0,
        crossSeedSiblingCount: candidate.crossSeedSiblingCount,
        hasProtectedCrossSeedSibling: candidate.hasProtectedCrossSeedSibling
      )
    }

    return RedactedReclaimReport(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      totalCandidates: report.candidates.count,
      returnedCount: returned.count,
      totalReclaimableBytes: report.totalReclaimableBytes,
      lockedHitAndRunCount: report.exclusions.hitAndRunProtectedCount,
      lockedHitAndRunBytes: report.lockedHitAndRunBytes,
      candidates: returned
    )
  }

  /// Re-announces explicit torrent IDs or errored torrents, enforcing per-torrent cooldowns.
  public func reannounce(
    server: String? = nil,
    torrentIDs: [String]? = nil,
    errorsOnly: Bool = false
  ) async throws -> RedactedReannounceResult {
    let cleanedIDs = (torrentIDs ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard errorsOnly || !cleanedIDs.isEmpty else {
      throw PurePTAutomationError.invalidArguments(
        "Specify at least one torrent ID or set errorsOnly to true."
      )
    }

    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let torrents = try await performRPC(profile: profile) {
      try await backend.getTorrents()
    }

    var targetIDs: [TorrentID] = []
    var missingIDs: [String] = []

    if !cleanedIDs.isEmpty {
      let resolved = Self.resolveTorrents(matching: cleanedIDs, in: torrents)
      let candidates = errorsOnly ? resolved.matched.filter(\.hasError) : resolved.matched
      targetIDs = candidates.map(\.id)
      missingIDs = resolved.missingIDs
    } else {
      targetIDs = torrents.filter(\.hasError).map(\.id)
    }

    let now = nowProvider()
    let partition = await rateLimiter.partitionAllowed(
      profileID: profile.id,
      torrentIDs: targetIDs,
      now: now
    )

    let maxBatch = rateLimiter.maxBatchSize
    let truncatedCount = max(0, partition.allowed.count - maxBatch)
    let batchToAnnounce = Array(partition.allowed.prefix(maxBatch))

    if !batchToAnnounce.isEmpty {
      try await performRPC(profile: profile) {
        try await backend.reannounceTorrents(ids: batchToAnnounce)
      }
      await rateLimiter.recordReannounce(
        profileID: profile.id,
        torrentIDs: batchToAnnounce,
        now: nowProvider()
      )
    }

    return RedactedReannounceResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      reannouncedIDs: batchToAnnounce.map(\.rawValue),
      skippedCooldown: partition.skipped.map {
        RedactedSkippedCooldown(
          torrentID: $0.id.rawValue,
          retryAfterSeconds: $0.retryAfterSeconds
        )
      },
      missingIDs: missingIDs,
      truncatedCount: truncatedCount
    )
  }

  /// Queries or updates Turtle Mode without touching DHT/PEX/LPD discovery flags.
  public func setTurtleMode(
    server: String? = nil,
    action: AutomationTurtleAction?
  ) async throws -> RedactedTurtleModeResult {
    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)

    let verified = try await performRPC(profile: profile) {
      let current = try await backend.getSession()
      guard let action else {
        return current
      }

      let targetEnabled: Bool
      switch action {
      case .enable:
        guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
          throw PurePTAutomationError.invalidTurtleModeLimits
        }
        targetEnabled = true
      case .disable:
        targetEnabled = false
      case .toggle:
        let next = !current.altSpeedEnabled
        if next {
          guard current.altSpeedDown >= 1 && current.altSpeedUp >= 1 else {
            throw PurePTAutomationError.invalidTurtleModeLimits
          }
        }
        targetEnabled = next
      }

      // Preserve PT Safe Mode: send ONLY altSpeedEnabled in SessionUpdate.
      try await backend.setSession(SessionUpdate(altSpeedEnabled: targetEnabled))
      return try await backend.getSession()
    }

    return RedactedTurtleModeResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      isEnabled: verified.altSpeedEnabled,
      altSpeedDownKBps: verified.altSpeedDown,
      altSpeedUpKBps: verified.altSpeedUp
    )
  }

  /// Pauses torrents while enforcing `HitAndRunPolicy` protection against pausing H&R torrents.
  public func pauseTorrents(
    server: String? = nil,
    torrentIDs: [String]? = nil,
    pauseAll: Bool = false,
    includeProtected: Bool = false
  ) async throws -> RedactedPauseResult {
    let cleanedIDs = (torrentIDs ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard pauseAll || !cleanedIDs.isEmpty else {
      throw PurePTAutomationError.invalidArguments(
        "Specify torrent IDs or set pauseAll to true."
      )
    }

    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let torrents = try await performRPC(profile: profile) {
      try await backend.getTorrents()
    }
    let policy = store.loadHitAndRunPolicy()

    let targets: [Torrent]
    let missingIDs: [String]
    if pauseAll {
      targets = torrents
      missingIDs = []
    } else {
      let resolved = Self.resolveTorrents(matching: cleanedIDs, in: torrents)
      targets = resolved.matched
      missingIDs = resolved.missingIDs
    }

    var toPauseIDs: [TorrentID] = []
    var alreadyPausedIDs: [String] = []
    var blockedProtected: [RedactedBlockedProtectedTorrent] = []

    for torrent in targets {
      if torrent.status.isPaused {
        alreadyPausedIDs.append(torrent.id.rawValue)
        continue
      }
      let evaluation = policy.evaluate(for: torrent)
      if evaluation.isProtected && !(policy.allowExternalPauseOfProtected && includeProtected) {
        blockedProtected.append(
          RedactedBlockedProtectedTorrent(
            torrentID: torrent.id.rawValue,
            torrentName: SensitiveTextRedactor.redactSensitiveText(torrent.name),
            remainingSummary: SensitiveTextRedactor.redactSensitiveText(
              evaluation.shortRemainingSummary
            )
          )
        )
        continue
      }
      toPauseIDs.append(torrent.id)
    }

    if !toPauseIDs.isEmpty {
      try await performRPC(profile: profile) {
        try await backend.stopTorrents(ids: toPauseIDs)
      }
    }

    return RedactedPauseResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      pausedIDs: toPauseIDs.map(\.rawValue),
      alreadyPausedIDs: alreadyPausedIDs,
      blockedProtectedTorrents: blockedProtected,
      missingIDs: missingIDs,
      policyAllowsExternalProtectedPause: policy.allowExternalPauseOfProtected
    )
  }

  /// Adds a local `.torrent` file, magnet URI, or HTTP(S) torrent URL after PT Safe verification.
  public func addTorrent(
    server: String? = nil,
    source: String,
    downloadDir: String? = nil,
    paused: Bool = false,
    labels: [String] = []
  ) async throws -> RedactedAddTorrentResult {
    let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedSource.isEmpty else {
      throw PurePTAutomationError.invalidArguments("Torrent source cannot be empty.")
    }

    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveDir = (trimmedDir?.isEmpty == false) ? trimmedDir : nil
    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)

    let profile = try resolveProfile(matching: server)
    let backend = await backend(for: profile)
    let ptSafeRequired = !paused && store.isPTSafeModeEnabled()

    let isMagnetOrHTTP =
      trimmedSource.lowercased().hasPrefix("magnet:?")
      || trimmedSource.lowercased().hasPrefix("http://")
      || trimmedSource.lowercased().hasPrefix("https://")

    let parsedTorrent: TorrentFileMetadata?
    if isMagnetOrHTTP {
      parsedTorrent = nil
    } else {
      let fileURL = Self.resolveLocalFileURL(from: trimmedSource)
      guard FileManager.default.fileExists(atPath: fileURL.path) else {
        throw PurePTAutomationError.fileNotFound(trimmedSource)
      }
      do {
        parsedTorrent = try TorrentFileParser.parse(url: fileURL)
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        throw PurePTAutomationError.invalidTorrentFile(detail)
      }
    }

    if ptSafeRequired {
      let verifiedConfig = try await performRPC(profile: profile) {
        var config = try await backend.getSession()
        if !config.isPTSafe {
          try await backend.enforcePTSafeMode()
          config = try await backend.getSession()
        }
        return config
      }
      guard verifiedConfig.isPTSafe else {
        throw PurePTAutomationError.ptSafeModeBlocked(
          serverName: profile.name,
          unsafeProtocols: verifiedConfig.unsafeProtocols
        )
      }
    }

    let addResult = try await performRPC(profile: profile) {
      if let parsedTorrent {
        return try await backend.addTorrent(
          metainfoBase64: parsedTorrent.metainfoBase64,
          downloadDir: effectiveDir,
          paused: paused,
          labels: normalizedLabels,
          filesUnwanted: []
        )
      }
      return try await backend.addTorrent(
        filenameOrMagnet: trimmedSource,
        downloadDir: effectiveDir,
        paused: paused,
        labels: normalizedLabels
      )
    }

    let reportedTorrentID: String? =
      (profile.engine == .qbittorrent && addResult.id.isFallbackTransmissionID)
      ? nil
      : SensitiveTextRedactor.redactSensitiveText(addResult.id.rawValue)

    return RedactedAddTorrentResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      torrentID: reportedTorrentID,
      torrentName: SensitiveTextRedactor.redactSensitiveText(
        addResult.name.isEmpty ? (parsedTorrent?.name ?? "Torrent") : addResult.name
      ),
      isDuplicate: addResult.isDuplicate,
      paused: paused,
      ptSafeModeVerified: ptSafeRequired
    )
  }

  /// Encodes `value` to UTF-8 JSON after recursively redacting every string in the JSON tree.
  public static func encodeRedactedJSON<T: Encodable>(
    _ value: T,
    prettyPrinted: Bool = false
  ) throws -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.nonConformingFloatEncodingStrategy = .convertToString(
      positiveInfinity: "Infinity",
      negativeInfinity: "-Infinity",
      nan: "NaN"
    )
    let rawData = try encoder.encode(value)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: rawData)
    let redactedTree = decoded.redactingStrings()

    let outEncoder = JSONEncoder()
    outEncoder.dateEncodingStrategy = .iso8601
    outEncoder.nonConformingFloatEncodingStrategy = .convertToString(
      positiveInfinity: "Infinity",
      negativeInfinity: "-Infinity",
      nan: "NaN"
    )
    if prettyPrinted {
      outEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    } else {
      outEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }
    let outData = try outEncoder.encode(redactedTree)
    return String(decoding: outData, as: UTF8.self)
  }

  // MARK: - Helpers

  private func backend(for profile: ServerProfile) async -> any TorrentBackend {
    var validIDs = Set(store.loadStoredProfiles().map(\.id))
    validIDs.insert(profile.id)
    return await backendCache.backend(
      for: profile,
      validProfileIDs: validIDs,
      factory: backendFactory
    )
  }

  private func resolveProfile(matching query: String?) throws -> ServerProfile {
    do {
      return try store.resolveProfile(matching: query)
    } catch let error as PurePTStoreError {
      throw PurePTAutomationError.storeError(error)
    }
  }

  private func performRPC<T>(
    profile: ServerProfile,
    operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await operation()
    } catch let error as PurePTAutomationError {
      throw error
    } catch {
      let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      throw PurePTAutomationError.rpcFailed(
        serverName: profile.name,
        detail: SensitiveTextRedactor.redactSensitiveText(detail)
      )
    }
  }

  private static func resolveLocalFileURL(from rawPath: String) -> URL {
    if rawPath.lowercased().hasPrefix("file://"), let fileURL = URL(string: rawPath),
      fileURL.isFileURL
    {
      return fileURL.standardizedFileURL
    }
    let expanded = (rawPath as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL
  }

  private static func resolveTorrents(
    matching rawIDs: [String],
    in torrents: [Torrent]
  ) -> (matched: [Torrent], missingIDs: [String]) {
    var byKey: [String: Torrent] = [:]
    for torrent in torrents {
      byKey[torrent.id.rawValue.lowercased()] = torrent
      if !torrent.hashString.isEmpty {
        byKey[torrent.hashString.lowercased()] = torrent
      }
      if let txID = torrent.transmissionID {
        byKey[String(txID)] = torrent
      }
    }

    var seenTorrentIDs = Set<TorrentID>()
    var matched: [Torrent] = []
    var missing: [String] = []

    for raw in rawIDs {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      let canonicalKey =
        TorrentID(validating: trimmed)?.rawValue.lowercased() ?? trimmed.lowercased()
      if let torrent = byKey[canonicalKey] ?? byKey[trimmed.lowercased()] {
        if seenTorrentIDs.insert(torrent.id).inserted {
          matched.append(torrent)
        }
      } else {
        missing.append(SensitiveTextRedactor.redactSensitiveText(trimmed))
      }
    }
    return (matched, missing)
  }

  private enum NormalizedStatusFilter {
    case all, active, downloading, seeding, paused, verifying, error
  }

  private static func parseStatusFilter(_ raw: String?) throws -> NormalizedStatusFilter? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return nil }
    switch trimmed {
    case "all": return .all
    case "active": return .active
    case "downloading": return .downloading
    case "seeding": return .seeding
    case "paused", "stopped": return .paused
    case "verifying", "checking": return .verifying
    case "error", "errors": return .error
    default:
      throw PurePTAutomationError.invalidArguments("Unsupported status filter '\(trimmed)'.")
    }
  }

  private static func parseHitAndRunFilter(_ raw: String?) throws -> HitAndRunStatus? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return nil }
    switch trimmed {
    case "protected": return .protected
    case "satisfied", "cleared": return .satisfied
    case "pending", "pending_completion", "pendingcompletion": return .pendingCompletion
    case "not_applicable", "notapplicable", "none": return .notApplicable
    default:
      throw PurePTAutomationError.invalidArguments("Unsupported H&R status filter '\(trimmed)'.")
    }
  }

  private static func matchesStatusFilter(
    _ torrent: Torrent,
    evaluation: HitAndRunEvaluation,
    filter: NormalizedStatusFilter
  ) -> Bool {
    switch filter {
    case .all:
      return true
    case .active:
      return torrent.isActive
    case .downloading:
      return torrent.status == .download || torrent.status == .downloadWait
    case .seeding:
      return torrent.status.isSeedingGroup
    case .paused:
      return torrent.status.isPaused
    case .verifying:
      return torrent.status == .check || torrent.status == .checkWait
    case .error:
      return torrent.hasError
    }
  }

  private static func makeTorrentSummary(
    _ torrent: Torrent,
    evaluation: HitAndRunEvaluation
  ) -> RedactedTorrentSummary {
    let statusTag: String
    switch torrent.status {
    case .stopped: statusTag = "paused"
    case .checkWait, .check: statusTag = "verifying"
    case .downloadWait, .download: statusTag = "downloading"
    case .seedWait, .seed: statusTag = "seeding"
    }

    let hnrTag: String
    switch evaluation.status {
    case .notApplicable: hnrTag = "not_applicable"
    case .pendingCompletion: hnrTag = "pending_completion"
    case .protected: hnrTag = "protected"
    case .satisfied: hnrTag = "satisfied"
    }

    let rawRatio = torrent.uploadRatio
    let isInfinite = rawRatio == -2 || rawRatio.isInfinite
    let finiteRatio = (!isInfinite && rawRatio.isFinite && rawRatio >= 0) ? rawRatio : 0

    return RedactedTorrentSummary(
      id: torrent.id.rawValue,
      name: SensitiveTextRedactor.redactSensitiveText(torrent.name),
      status: statusTag,
      progress: torrent.displayedProgress,
      totalSizeBytes: torrent.totalSize,
      uploadRateBytesPerSecond: torrent.rateUpload,
      downloadRateBytesPerSecond: torrent.rateDownload,
      uploadRatio: finiteRatio,
      isInfiniteRatio: isInfinite,
      secondsSeeding: torrent.secondsSeeding,
      etaSeconds: torrent.eta,
      trackerHosts: torrent.allTrackerHosts,
      labels: torrent.labels.map { SensitiveTextRedactor.redactSensitiveText($0) },
      hasError: torrent.hasError,
      errorMessage: torrent.displayErrorMessage.map {
        SensitiveTextRedactor.redactSensitiveText($0)
      },
      hitAndRunStatus: hnrTag,
      isHitAndRunProtected: evaluation.isProtected,
      hitAndRunRemainingSummary: SensitiveTextRedactor.redactSensitiveText(
        evaluation.shortRemainingSummary
      ),
      isPrivate: torrent.isPrivate
    )
  }
}
