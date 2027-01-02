import CryptoKit
import Darwin
import Foundation
import OSLog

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
  /// Cross-process re-announce rate limiter could not safely persist or lock state.
  case rateLimiterUnavailable(detail: String)
  /// Torrent was added, but applying post-add labels via `torrent-set` failed.
  case labelAssignmentFailed(serverName: String, torrentName: String, detail: String)
  /// Import routing held the add for review instead of falling back to another server.
  case routingHeld(detail: String)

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
    case .rateLimiterUnavailable(let detail):
      raw = "Re-announce rate limiter unavailable: \(detail)"
    case .labelAssignmentFailed(let serverName, let torrentName, let detail):
      raw = "Added '\(torrentName)' on \(serverName), but failed to assign labels: \(detail)"
    case .routingHeld(let detail):
      raw = detail
    }
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }
}

/// Entry describing a torrent skipped by `ReannounceRateLimiter`.
public struct SkippedReannounce: Equatable, Sendable {
  /// Canonical torrent identifier string wrapper.
  public let id: TorrentID
  /// Seconds remaining before another re-announce is permitted.
  public let retryAfterSeconds: Int

  /// Creates a skipped re-announce entry.
  public init(id: TorrentID, retryAfterSeconds: Int) {
    self.id = id
    self.retryAfterSeconds = retryAfterSeconds
  }
}

/// Result of atomically reserving a bounded batch of torrent IDs before dispatch.
public struct ReannounceBatchReservation: Equatable, Sendable {
  /// Unique token identifying this reservation for conditional commit or release.
  public let token: UUID
  /// Server profile identifier owning this reservation.
  public let profileID: UUID
  /// Canonical torrent IDs reserved for immediate dispatch (bounded by `maxBatchSize`).
  public let allowed: [TorrentID]
  /// Unique candidate IDs skipped due to confirmed cooldowns or in-flight reservations.
  public let skipped: [SkippedReannounce]
  /// Count of eligible matched IDs omitted because the batch exceeded `maxBatchSize`.
  public let truncatedCount: Int

  /// Creates a batch reservation result.
  public init(
    token: UUID,
    profileID: UUID,
    allowed: [TorrentID],
    skipped: [SkippedReannounce],
    truncatedCount: Int
  ) {
    self.token = token
    self.profileID = profileID
    self.allowed = allowed
    self.skipped = skipped
    self.truncatedCount = truncatedCount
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

  private struct PendingRelease: Hashable {
    let key: Key
    let token: UUID
  }

  private struct ReservationEntry: Equatable {
    let token: UUID
    let reservedAt: Date
    let expiresAt: Date
    let ownerPID: Int32?
  }

  private struct PersistedReservation: Codable {
    let token: String
    let reservedAt: Double
    let expiresAt: Double
    let ownerPID: Int32?
  }

  private struct PersistedState: Codable {
    let schemaVersion: Int
    let confirmed: [String: Double]
    let confirmedRetentionSeconds: TimeInterval?
    let reservations: [String: PersistedReservation]
  }

  private struct LimiterState {
    var confirmed: [Key: Date] = [:]
    var confirmedRetentionSeconds: TimeInterval = 0
    var reservations: [Key: ReservationEntry] = [:]
  }

  private struct CoordinatorState {
    var statesByPersistenceKey: [String: LimiterState] = [:]
  }

  private final class InProcessCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var state = CoordinatorState()

    func withLock<T>(_ body: (inout CoordinatorState) -> T) -> T {
      lock.lock()
      defer { lock.unlock() }
      return body(&state)
    }
  }

  private final class CoordinatorRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let table = NSMapTable<UserDefaults, InProcessCoordinator>.weakToStrongObjects()

    func coordinator(for defaults: UserDefaults) -> InProcessCoordinator {
      lock.lock()
      defer { lock.unlock() }
      if let existing = table.object(forKey: defaults) {
        return existing
      }
      let created = InProcessCoordinator()
      table.setObject(created, forKey: defaults)
      return created
    }
  }

  private enum StateFileLoadResult {
    case loaded(state: LimiterState, sawMalformed: Bool)
    case missing
    case failed(detail: String)
  }

  private enum FileOperationOutcome<T: Sendable>: Sendable {
    case completed(value: T, state: LimiterState, persisted: Bool)
    case fallbackToInProcess
  }

  private struct FileOperationContext: Sendable {
    let defaultsBox: UserDefaultsBox?
    let persistenceKey: String
    let stateFileURL: URL
    let lockFileURL: URL
    let cooldownSeconds: TimeInterval
    let currentPID: Int32
    let pendingReleases: Set<PendingRelease>
    let fallbackState: LimiterState
  }

  /// Minimum cooldown seconds required between re-announces of the same torrent.
  public let cooldownSeconds: TimeInterval
  /// Maximum number of torrents allowed in a single re-announce batch.
  public let maxBatchSize: Int
  /// Maximum duration an in-flight reservation remains active before expiring.
  public let reservationTimeoutSeconds: TimeInterval

  private static let logger = Logger(subsystem: "PurePT", category: "ReannounceRateLimiter")
  private static let coordinatorRegistry = CoordinatorRegistry()
  private static let fileLockQueue = DispatchQueue(
    label: "com.purept.reannounce.lock",
    qos: .utility,
    attributes: .concurrent
  )
  private static let currentSchemaVersion = 1
  private static let maxFutureClockSkewSeconds: TimeInterval = 5
  private static let maxCooldownSeconds: TimeInterval = 86_400
  private static let defaultReservationTimeoutSeconds: TimeInterval = 60
  private static let maxStateFileBytes = 4 * 1024 * 1024

  private let defaultsBox: UserDefaultsBox?
  private let persistenceKey: String
  private let stateFileURL: URL?
  private let lockFileURL: URL?
  private let currentPID: Int32
  private let defaultNowProvider: @Sendable () -> Date
  private var lastReannounceByKey: [Key: Date] = [:]
  private var pendingReleases: Set<PendingRelease> = []
  private var reservationsByKey: [Key: ReservationEntry] = [:]

  /// Resolves the Application Support JSON state path for cross-process rate limiting.
  public static func defaultStateFileURL(
    suiteName: String = PurePTStore.appBundleIdentifier,
    persistenceKey: String = AppPersistenceKeys.reannounceCooldowns,
    fileManager: FileManager = .default
  ) -> URL {
    let appSupport =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
        "Library/Application Support",
        isDirectory: true
      )
    let fileName: String
    if suiteName == PurePTStore.appBundleIdentifier
      && persistenceKey == AppPersistenceKeys.reannounceCooldowns
    {
      fileName = "reannounce-cooldowns-v1.json"
    } else {
      let digest = SHA256.hash(data: Data("\(suiteName)\0\(persistenceKey)".utf8))
      let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
      fileName = "reannounce-cooldowns-v1-\(prefix).json"
    }
    return
      appSupport
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent(fileName, isDirectory: false)
  }

  /// Creates a rate limiter with the specified cooldown, batch cap, and optional persistence.
  public init(
    cooldownSeconds: TimeInterval = 60,
    maxBatchSize: Int = 100,
    userDefaultsBox: UserDefaultsBox? = nil,
    persistenceKey: String = AppPersistenceKeys.reannounceCooldowns,
    stateFileURL: URL? = nil,
    reservationTimeoutSeconds: TimeInterval = 60,
    nowProvider: @escaping @Sendable () -> Date = Date.init
  ) {
    self.cooldownSeconds =
      cooldownSeconds.isFinite
      ? min(max(0, cooldownSeconds), Self.maxCooldownSeconds)
      : 60
    self.maxBatchSize = max(1, maxBatchSize)
    self.reservationTimeoutSeconds =
      reservationTimeoutSeconds.isFinite && reservationTimeoutSeconds > 0
      ? min(reservationTimeoutSeconds, Self.maxCooldownSeconds)
      : Self.defaultReservationTimeoutSeconds
    self.defaultsBox = userDefaultsBox
    self.persistenceKey = persistenceKey
    let resolvedStateURL =
      stateFileURL
      ?? userDefaultsBox?.suiteName.map {
        Self.defaultStateFileURL(suiteName: $0, persistenceKey: persistenceKey)
      }
    self.stateFileURL = resolvedStateURL
    self.lockFileURL = resolvedStateURL?.appendingPathExtension("lock")
    self.currentPID = Darwin.getpid()
    self.defaultNowProvider = nowProvider
  }

  private var effectiveReservationTimeoutSeconds: TimeInterval {
    guard cooldownSeconds > 0 else { return 0 }
    return min(cooldownSeconds, reservationTimeoutSeconds)
  }

  /// Partitions unique `torrentIDs` into allowed IDs and cooldown-skipped IDs without reserving.
  public func partitionAllowed(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date? = nil
  ) async -> (allowed: [TorrentID], skipped: [(id: TorrentID, retryAfterSeconds: Int)]) {
    let cooldown = cooldownSeconds
    do {
      return try await withSynchronizedState(
        now: now,
        nowProvider: defaultNowProvider,
        failClosedOnIOError: true
      ) {
        state,
        effectiveNow -> (
          (allowed: [TorrentID], skipped: [(id: TorrentID, retryAfterSeconds: Int)]),
          writeState: Bool,
          writeDefaults: Bool
        ) in
        let partition = Self.partitionState(
          state,
          profileID: profileID,
          torrentIDs: torrentIDs,
          now: effectiveNow,
          cooldownSeconds: cooldown
        )
        return (
          (
            allowed: partition.eligible,
            skipped: partition.skipped.map { (id: $0.id, retryAfterSeconds: $0.retryAfterSeconds) }
          ),
          writeState: false,
          writeDefaults: false
        )
      }
    } catch {
      let detail = Self.redactedErrorDetail(error)
      Self.logger.error(
        "Failing closed in partitionAllowed: \(detail, privacy: .public)"
      )
      guard cooldownSeconds > 0 else {
        var seen = Set<TorrentID>()
        let unique = torrentIDs.filter { seen.insert($0).inserted }
        return (unique, [])
      }
      var seen = Set<TorrentID>()
      let retryAfter = max(1, Int(ceil(cooldownSeconds)))
      let skipped = torrentIDs.compactMap { id -> (id: TorrentID, retryAfterSeconds: Int)? in
        guard seen.insert(id).inserted else { return nil }
        return (id: id, retryAfterSeconds: retryAfter)
      }
      return ([], skipped)
    }
  }

  /// Atomically reserves at most `maxBatchSize` eligible unique IDs before RPC dispatch.
  ///
  /// Throws `PurePTAutomationError.rateLimiterUnavailable` if cross-process state cannot be
  /// locked, read, or persisted safely.
  public func reserveBatch(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date? = nil
  ) async throws -> ReannounceBatchReservation {
    try await reserveBatch(
      profileID: profileID,
      torrentIDs: torrentIDs,
      now: now,
      nowProvider: defaultNowProvider
    )
  }

  func reserveBatch(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date? = nil,
    nowProvider: @escaping @Sendable () -> Date
  ) async throws -> ReannounceBatchReservation {
    let cooldown = cooldownSeconds
    let maxBatch = maxBatchSize
    let effectiveTimeout = effectiveReservationTimeoutSeconds
    let pid = currentPID
    return try await withSynchronizedState(
      now: now,
      nowProvider: nowProvider,
      failClosedOnIOError: true
    ) { state, effectiveNow in
      let partition = Self.partitionState(
        state,
        profileID: profileID,
        torrentIDs: torrentIDs,
        now: effectiveNow,
        cooldownSeconds: cooldown
      )
      let allowed = Array(partition.eligible.prefix(maxBatch))
      let truncatedCount = max(0, partition.eligible.count - maxBatch)
      let token = UUID()
      var wroteReservation = false

      if cooldown > 0 && !allowed.isEmpty {
        let expiresAt = effectiveNow.addingTimeInterval(effectiveTimeout)
        let entry = ReservationEntry(
          token: token,
          reservedAt: effectiveNow,
          expiresAt: expiresAt,
          ownerPID: pid
        )
        for torrentID in allowed {
          state.reservations[Key(profileID: profileID, torrentID: torrentID)] = entry
        }
        wroteReservation = true
      }

      let reservation = ReannounceBatchReservation(
        token: token,
        profileID: profileID,
        allowed: allowed,
        skipped: partition.skipped,
        truncatedCount: truncatedCount
      )
      return (reservation, writeState: wroteReservation, writeDefaults: false)
    }
  }

  /// Commits a successful reservation, clearing its matching token and recording cooldowns.
  public func commitReservation(
    _ reservation: ReannounceBatchReservation,
    now: Date? = nil
  ) async {
    await commitReservation(reservation, now: now, nowProvider: defaultNowProvider)
  }

  func commitReservation(
    _ reservation: ReannounceBatchReservation,
    now: Date? = nil,
    nowProvider: @escaping @Sendable () -> Date
  ) async {
    guard !reservation.allowed.isEmpty else { return }
    let cooldown = cooldownSeconds
    do {
      try await withSynchronizedState(
        now: now,
        nowProvider: nowProvider,
        failClosedOnIOError: false,
        finishing: reservation
      ) { state, effectiveNow in
        var stateChanged = false
        var defaultsChanged = false

        for torrentID in reservation.allowed {
          let key = Key(profileID: reservation.profileID, torrentID: torrentID)
          if state.reservations[key]?.token == reservation.token {
            state.reservations[key] = nil
            stateChanged = true
          }
          if cooldown > 0 {
            if let existing = state.confirmed[key] {
              if effectiveNow > existing {
                state.confirmed[key] = effectiveNow
                stateChanged = true
                defaultsChanged = true
              }
            } else {
              state.confirmed[key] = effectiveNow
              stateChanged = true
              defaultsChanged = true
            }
          }
        }

        return ((), writeState: stateChanged, writeDefaults: defaultsChanged)
      }
    } catch {
      let detail = Self.redactedErrorDetail(error)
      Self.logger.error(
        "Failed to commit reannounce reservation: \(detail, privacy: .public)"
      )
    }
  }

  /// Releases reservations still owned by `reservation.token` after failure or cancellation.
  public func releaseReservation(
    _ reservation: ReannounceBatchReservation,
    now: Date? = nil
  ) async {
    await releaseReservation(reservation, now: now, nowProvider: defaultNowProvider)
  }

  func releaseReservation(
    _ reservation: ReannounceBatchReservation,
    now: Date? = nil,
    nowProvider: @escaping @Sendable () -> Date
  ) async {
    guard !reservation.allowed.isEmpty else { return }
    do {
      try await withSynchronizedState(
        now: now,
        nowProvider: nowProvider,
        failClosedOnIOError: false,
        finishing: reservation
      ) { state, _ in
        var stateChanged = false
        for torrentID in reservation.allowed {
          let key = Key(profileID: reservation.profileID, torrentID: torrentID)
          if state.reservations[key]?.token == reservation.token {
            state.reservations[key] = nil
            stateChanged = true
          }
        }
        return ((), writeState: stateChanged, writeDefaults: false)
      }
    } catch {
      let detail = Self.redactedErrorDetail(error)
      Self.logger.error(
        "Failed to release reannounce reservation: \(detail, privacy: .public)"
      )
    }
  }

  /// Records successful re-announce timestamps for `torrentIDs`.
  public func recordReannounce(
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date? = nil
  ) async {
    guard !torrentIDs.isEmpty else { return }
    let cooldown = cooldownSeconds
    do {
      try await withSynchronizedState(
        now: now,
        nowProvider: defaultNowProvider,
        failClosedOnIOError: false
      ) { state, effectiveNow in
        var stateChanged = false
        var defaultsChanged = false
        for torrentID in torrentIDs {
          let key = Key(profileID: profileID, torrentID: torrentID)
          if cooldown > 0 {
            if let existing = state.confirmed[key] {
              if effectiveNow > existing {
                state.confirmed[key] = effectiveNow
                stateChanged = true
                defaultsChanged = true
              }
            } else {
              state.confirmed[key] = effectiveNow
              stateChanged = true
              defaultsChanged = true
            }
          }
        }
        return ((), writeState: stateChanged, writeDefaults: defaultsChanged)
      }
    } catch {
      let detail = Self.redactedErrorDetail(error)
      Self.logger.error(
        "Failed to record reannounce cooldown: \(detail, privacy: .public)"
      )
    }
  }

  private static func partitionState(
    _ state: LimiterState,
    profileID: UUID,
    torrentIDs: [TorrentID],
    now: Date,
    cooldownSeconds: TimeInterval
  ) -> (eligible: [TorrentID], skipped: [SkippedReannounce]) {
    var seen = Set<TorrentID>()
    var eligible: [TorrentID] = []
    var skipped: [SkippedReannounce] = []

    for torrentID in torrentIDs {
      guard seen.insert(torrentID).inserted else { continue }
      let key = Key(profileID: profileID, torrentID: torrentID)
      var remainingSeconds = 0

      if cooldownSeconds > 0, let lastDate = state.confirmed[key] {
        let elapsed = now.timeIntervalSince(lastDate)
        if elapsed >= -Self.maxFutureClockSkewSeconds && elapsed < cooldownSeconds {
          let boundedElapsed = max(0, elapsed)
          let remainingDouble = min(cooldownSeconds, max(1, ceil(cooldownSeconds - boundedElapsed)))
          remainingSeconds = max(remainingSeconds, max(1, Int(remainingDouble)))
        }
      }

      // pruneState has already validated every reservation against its owner's expiry.
      if let reservation = state.reservations[key] {
        let rawRemaining = reservation.expiresAt.timeIntervalSince(now)
        let boundedRemaining = min(Self.maxCooldownSeconds, max(1, ceil(rawRemaining)))
        remainingSeconds = max(remainingSeconds, max(1, Int(boundedRemaining)))
      }

      if remainingSeconds > 0 {
        skipped.append(SkippedReannounce(id: torrentID, retryAfterSeconds: remainingSeconds))
      } else {
        eligible.append(torrentID)
      }
    }
    return (eligible, skipped)
  }

  private func withSynchronizedState<T: Sendable>(
    now: Date?,
    nowProvider: @escaping @Sendable () -> Date,
    failClosedOnIOError: Bool,
    finishing: ReannounceBatchReservation? = nil,
    operation:
      @escaping @Sendable (inout LimiterState, Date) -> (
        T, writeState: Bool, writeDefaults: Bool
      )
  ) async throws -> T {
    // A disabled limiter must not prune another caller's shared state.
    guard cooldownSeconds > 0 else {
      var empty = LimiterState()
      return operation(&empty, now ?? nowProvider()).0
    }
    if let stateFileURL, let lockFileURL {
      let context = FileOperationContext(
        defaultsBox: defaultsBox,
        persistenceKey: persistenceKey,
        stateFileURL: stateFileURL,
        lockFileURL: lockFileURL,
        cooldownSeconds: cooldownSeconds,
        currentPID: currentPID,
        pendingReleases: pendingReleases,
        fallbackState: LimiterState(
          confirmed: lastReannounceByKey,
          reservations: reservationsByKey
        )
      )
      let outcome: FileOperationOutcome<T> =
        try await withCheckedThrowingContinuation { continuation in
          Self.fileLockQueue.async {
            do {
              let result = try Self.runFileBackedOperation(
                context: context,
                now: now,
                nowProvider: nowProvider,
                failClosedOnIOError: failClosedOnIOError,
                operation: operation
              )
              continuation.resume(returning: result)
            } catch {
              continuation.resume(throwing: error)
            }
          }
        }
      if case .completed(_, _, persisted: true) = outcome {
        pendingReleases.subtract(context.pendingReleases)
      } else if let finishing {
        for id in finishing.allowed {
          let key = Key(profileID: finishing.profileID, torrentID: id)
          pendingReleases.insert(PendingRelease(key: key, token: finishing.token))
        }
      }
      switch outcome {
      case .completed(let value, let updated, _):
        // Preserve successes recorded by another call while this actor awaited file I/O.
        var confirmed = updated.confirmed
        for (key, date) in lastReannounceByKey where context.fallbackState.confirmed[key] != date {
          confirmed[key] = max(confirmed[key] ?? date, date)
        }
        lastReannounceByKey = confirmed
        reservationsByKey = updated.reservations
        return value
      case .fallbackToInProcess:
        return runInProcessOperation(
          now: now,
          nowProvider: nowProvider,
          operation: operation
        )
      }
    }

    return runInProcessOperation(now: now, nowProvider: nowProvider, operation: operation)
  }

  private static func runFileBackedOperation<T: Sendable>(
    context: FileOperationContext,
    now: Date?,
    nowProvider: @escaping @Sendable () -> Date,
    failClosedOnIOError: Bool,
    operation: (inout LimiterState, Date) -> (T, writeState: Bool, writeDefaults: Bool)
  ) throws -> FileOperationOutcome<T> {
    let lockFD: Int32
    switch openExclusiveLock(at: context.lockFileURL) {
    case .success(let fd):
      lockFD = fd
    case .failure(let detail):
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      logger.error(
        "Failed to acquire cross-process reannounce lock: \(redacted, privacy: .public)"
      )
      if failClosedOnIOError {
        throw PurePTAutomationError.rateLimiterUnavailable(detail: redacted)
      }
      return .fallbackToInProcess
    }
    defer { _ = Darwin.close(lockFD) }

    // Evaluate `now` strictly after acquiring the exclusive lock so a delayed caller cannot
    // mistake a newer caller's active reservation/cooldown for future clock skew.
    let effectiveNow = now ?? nowProvider()
    var state = LimiterState()
    var sawMalformedState = false
    let fileLoad = readStateFile(at: context.stateFileURL, now: effectiveNow)
    let fileLoadedOK: Bool
    switch fileLoad {
    case .loaded(let loadedState, let sawMalformed):
      state = loadedState
      sawMalformedState = sawMalformed
      fileLoadedOK = true
    case .missing:
      fileLoadedOK = true
    case .failed(let detail):
      let redacted = SensitiveTextRedactor.redactSensitiveText(detail)
      logger.error(
        "Failed to read reannounce rate limiter state file: \(redacted, privacy: .public)"
      )
      if failClosedOnIOError {
        throw PurePTAutomationError.rateLimiterUnavailable(detail: redacted)
      }
      state = context.fallbackState
      sawMalformedState = true
      fileLoadedOK = false
    }

    // Retry confirmations kept locally after a failed lock, read or write. Never replay
    // reservations from the snapshot, since another helper may already have released them.
    var recoveredConfirmation = false
    for (key, date) in context.fallbackState.confirmed {
      let elapsed = effectiveNow.timeIntervalSince(date)
      guard elapsed >= -maxFutureClockSkewSeconds, elapsed < context.cooldownSeconds else {
        continue
      }
      if let existing = state.confirmed[key], existing >= date { continue }
      state.confirmed[key] = date
      recoveredConfirmation = true
    }

    let defaultsMerge = mergeConfirmedFromDefaults(
      into: &state.confirmed,
      defaultsBox: context.defaultsBox,
      persistenceKey: context.persistenceKey,
      now: effectiveNow
    )
    // Retry failed releases under the file lock, without touching a successor's token.
    var released = false
    for pending in context.pendingReleases {
      if state.reservations[pending.key]?.token == pending.token {
        state.reservations[pending.key] = nil
        released = true
      }
    }
    let priorRetention = state.confirmedRetentionSeconds
    let pruned = pruneState(
      &state,
      now: effectiveNow,
      cooldownSeconds: context.cooldownSeconds,
      currentPID: context.currentPID
    )
    let (result, writeState, writeDefaults) = operation(&state, effectiveNow)

    let retentionChanged =
      !state.confirmed.isEmpty && priorRetention != state.confirmedRetentionSeconds
    let needsWrite =
      sawMalformedState || pruned.stateChanged || writeState || recoveredConfirmation
      || released || retentionChanged || defaultsMerge.mergedAny
    var persisted = fileLoadedOK
    if fileLoadedOK && needsWrite {
      if case .failure(let error) = writeStateFile(state, to: context.stateFileURL) {
        persisted = false
        let detail = redactedErrorDetail(error)
        logger.error(
          "Failed to persist reannounce rate limiter state file: \(detail, privacy: .public)"
        )
        if failClosedOnIOError {
          throw PurePTAutomationError.rateLimiterUnavailable(detail: detail)
        }
      }
    }
    if defaultsMerge.sawMalformed || pruned.confirmedChanged || writeDefaults {
      persistConfirmedToDefaults(
        state.confirmed,
        defaultsBox: context.defaultsBox,
        persistenceKey: context.persistenceKey
      )
    }

    return .completed(value: result, state: state, persisted: persisted)
  }

  private func runInProcessOperation<T>(
    now: Date?,
    nowProvider: @escaping @Sendable () -> Date,
    operation: @Sendable (inout LimiterState, Date) -> (T, writeState: Bool, writeDefaults: Bool)
  ) -> T {
    guard let defaults = defaultsBox?.defaults else {
      let effectiveNow = now ?? nowProvider()
      var state = LimiterState(confirmed: lastReannounceByKey, reservations: reservationsByKey)
      let pruned = Self.pruneState(
        &state,
        now: effectiveNow,
        cooldownSeconds: cooldownSeconds,
        currentPID: currentPID
      )
      let (result, writeState, writeDefaults) = operation(&state, effectiveNow)
      if pruned.stateChanged || writeState || writeDefaults {
        lastReannounceByKey = state.confirmed
        reservationsByKey = state.reservations
      }
      return result
    }

    let coordinator = Self.coordinatorRegistry.coordinator(for: defaults)
    return coordinator.withLock { coordState in
      let effectiveNow = now ?? nowProvider()
      // An external writer can replace the defaults dictionary with an older snapshot.
      // Merge it with the coordinator's live confirmations before checking eligibility.
      var state = coordState.statesByPersistenceKey[persistenceKey] ?? LimiterState()
      state.confirmed = state.confirmed.filter {
        effectiveNow.timeIntervalSince($0.value) >= -Self.maxFutureClockSkewSeconds
      }
      let defaultsMerge = Self.mergeConfirmedFromDefaults(
        into: &state.confirmed,
        defaultsBox: defaultsBox,
        persistenceKey: persistenceKey,
        now: effectiveNow
      )
      let pruned = Self.pruneState(
        &state,
        now: effectiveNow,
        cooldownSeconds: cooldownSeconds,
        currentPID: currentPID
      )
      let (result, _, writeDefaults) = operation(&state, effectiveNow)

      coordState.statesByPersistenceKey[persistenceKey] =
        state.confirmed.isEmpty && state.reservations.isEmpty ? nil : state
      if defaultsMerge.sawMalformed || pruned.confirmedChanged || writeDefaults {
        Self.persistConfirmedToDefaults(
          state.confirmed,
          defaultsBox: defaultsBox,
          persistenceKey: persistenceKey
        )
      }

      lastReannounceByKey = state.confirmed
      reservationsByKey = state.reservations
      return result
    }
  }

  private static func isReservationActive(
    _ entry: ReservationEntry,
    now: Date,
    currentPID: Int32
  ) -> Bool {
    let reservedTS = entry.reservedAt.timeIntervalSince1970
    let expiresTS = entry.expiresAt.timeIntervalSince1970
    guard reservedTS.isFinite, expiresTS.isFinite, expiresTS > reservedTS,
      expiresTS - reservedTS <= maxCooldownSeconds
    else {
      return false
    }
    let elapsed = now.timeIntervalSince(entry.reservedAt)
    guard elapsed >= -Self.maxFutureClockSkewSeconds,
      now < entry.expiresAt
    else {
      return false
    }
    if let ownerPID = entry.ownerPID {
      guard ownerPID > 0 else { return false }
      if ownerPID != currentPID && !Self.isProcessAlive(ownerPID) {
        return false
      }
    }
    return true
  }

  private static func pruneState(
    _ state: inout LimiterState,
    now: Date,
    cooldownSeconds: TimeInterval,
    currentPID: Int32
  ) -> (confirmedChanged: Bool, reservationsChanged: Bool, stateChanged: Bool) {
    let previousConfirmedCount = state.confirmed.count
    let previousReservationCount = state.reservations.count

    // Keep timestamps for the longest shared cooldown. Each reader still decides
    // eligibility using its own cooldown in partitionState.
    let retention = max(state.confirmedRetentionSeconds, cooldownSeconds)
    state.confirmed = state.confirmed.filter { _, lastDate in
      let elapsed = now.timeIntervalSince(lastDate)
      return elapsed >= -Self.maxFutureClockSkewSeconds && elapsed < retention
    }
    state.confirmedRetentionSeconds = state.confirmed.isEmpty ? cooldownSeconds : retention
    state.reservations = state.reservations.filter { _, entry in
      isReservationActive(entry, now: now, currentPID: currentPID)
    }

    let confirmedChanged = state.confirmed.count != previousConfirmedCount
    let reservationsChanged = state.reservations.count != previousReservationCount
    return (confirmedChanged, reservationsChanged, confirmedChanged || reservationsChanged)
  }

  private static func mergeConfirmedFromDefaults(
    into confirmed: inout [Key: Date],
    defaultsBox: UserDefaultsBox?,
    persistenceKey: String,
    now: Date
  ) -> (sawMalformed: Bool, mergedAny: Bool) {
    var sawMalformed = false
    var mergedAny = false
    guard let defaults = defaultsBox?.defaults,
      let rawObject = defaults.object(forKey: persistenceKey)
    else {
      return (false, false)
    }
    guard let raw = rawObject as? [String: Any] else {
      return (true, false)
    }

    for (rawKey, rawValue) in raw {
      guard let key = Key(storageKey: rawKey) else {
        sawMalformed = true
        continue
      }
      if let number = rawValue as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        sawMalformed = true
        continue
      }
      guard let timestamp = (rawValue as? NSNumber)?.doubleValue, timestamp.isFinite else {
        sawMalformed = true
        continue
      }
      let persistedDate = Date(timeIntervalSince1970: timestamp)
      let elapsed = now.timeIntervalSince(persistedDate)
      guard elapsed >= -Self.maxFutureClockSkewSeconds else {
        sawMalformed = true
        continue
      }
      if let existing = confirmed[key] {
        if persistedDate > existing {
          confirmed[key] = persistedDate
          mergedAny = true
        }
      } else {
        confirmed[key] = persistedDate
        mergedAny = true
      }
    }
    return (sawMalformed, mergedAny)
  }

  private static func persistConfirmedToDefaults(
    _ confirmed: [Key: Date],
    defaultsBox: UserDefaultsBox?,
    persistenceKey: String
  ) {
    guard let defaults = defaultsBox?.defaults else { return }
    if confirmed.isEmpty {
      defaults.removeObject(forKey: persistenceKey)
      return
    }
    var payload: [String: Double] = [:]
    payload.reserveCapacity(confirmed.count)
    for (key, date) in confirmed {
      payload[key.storageKey] = date.timeIntervalSince1970
    }
    defaults.set(payload, forKey: persistenceKey)
  }

  @_silgen_name("flock")
  private static func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32
  private static func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 {
      return true
    }
    return errno != ESRCH
  }

  private enum LockOpenResult {
    case success(Int32)
    case failure(String)
  }

  private static func redactedErrorDetail(_ error: Error) -> String {
    let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    return SensitiveTextRedactor.redactSensitiveText(raw)
  }

  private static func posixErrorMessage(_ code: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    let status = Darwin.strerror_r(code, &buffer, buffer.count)
    if status == 0 {
      let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
      let message = String(decoding: bytes, as: UTF8.self)
      if !message.isEmpty {
        return "\(message) (errno \(code))"
      }
    }
    return "POSIX error \(code)"
  }

  private static func openExclusiveLock(at lockFileURL: URL) -> LockOpenResult {
    let parentDir = lockFileURL.deletingLastPathComponent()
    do {
      if !FileManager.default.fileExists(atPath: parentDir.path) {
        try FileManager.default.createDirectory(
          at: parentDir,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
      }
    } catch {
      return .failure("lock directory creation failed: \(redactedErrorDetail(error))")
    }

    let fd: Int32 = lockFileURL.withUnsafeFileSystemRepresentation { ptr in
      guard let ptr else {
        errno = EINVAL
        return -1
      }
      return Darwin.open(
        ptr,
        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK,
        mode_t(0o600)
      )
    }
    guard fd >= 0 else {
      return .failure("lock open failed: \(posixErrorMessage(errno))")
    }

    var statBuf = stat()
    guard Darwin.fstat(fd, &statBuf) == 0 else {
      let code = errno
      _ = Darwin.close(fd)
      return .failure("lock fstat failed: \(posixErrorMessage(code))")
    }
    guard (statBuf.st_mode & S_IFMT) == S_IFREG else {
      _ = Darwin.close(fd)
      return .failure("lock path is not a regular file")
    }

    guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
      let code = errno
      _ = Darwin.close(fd)
      return .failure("lock fchmod failed: \(posixErrorMessage(code))")
    }

    let deadline = ContinuousClock.now + .seconds(2)
    while posixFlock(fd, LOCK_EX | LOCK_NB) != 0 {
      let code = errno
      guard code == EWOULDBLOCK || code == EINTR else {
        _ = Darwin.close(fd)
        return .failure("flock failed: \(posixErrorMessage(code))")
      }
      guard ContinuousClock.now < deadline else {
        _ = Darwin.close(fd)
        return .failure("timed out waiting for reannounce lock")
      }
      Darwin.usleep(10_000)
    }
    return .success(fd)
  }

  private static func readStateFile(at stateFileURL: URL, now: Date) -> StateFileLoadResult {
    let fd: Int32 = stateFileURL.withUnsafeFileSystemRepresentation { ptr in
      guard let ptr else {
        errno = EINVAL
        return -1
      }
      return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    }
    if fd < 0 {
      let code = errno
      if code == ENOENT {
        return .missing
      }
      if code == ELOOP || code == ENXIO {
        return .loaded(state: LimiterState(), sawMalformed: true)
      }
      return .failed(detail: "state open failed: \(posixErrorMessage(code))")
    }
    defer { _ = Darwin.close(fd) }

    var statBuf = stat()
    guard Darwin.fstat(fd, &statBuf) == 0 else {
      return .failed(detail: "state fstat failed: \(posixErrorMessage(errno))")
    }
    if (statBuf.st_mode & S_IFMT) == S_IFDIR {
      return .failed(detail: "state path is a directory")
    }
    guard (statBuf.st_mode & S_IFMT) == S_IFREG else {
      return .loaded(state: LimiterState(), sawMalformed: true)
    }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
      let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
        guard let baseAddress = rawBuffer.baseAddress else { return 0 }
        return Darwin.read(fd, baseAddress, rawBuffer.count)
      }
      if count < 0 {
        let code = errno
        if code == EINTR {
          continue
        }
        return .failed(detail: "state read failed: \(posixErrorMessage(code))")
      }
      if count == 0 {
        break
      }
      if data.count + count > maxStateFileBytes {
        return .loaded(state: LimiterState(), sawMalformed: true)
      }
      data.append(buffer, count: count)
    }

    guard !data.isEmpty else {
      return .loaded(state: LimiterState(), sawMalformed: true)
    }

    guard let decoded = try? JSONDecoder().decode(PersistedState.self, from: data),
      decoded.schemaVersion == currentSchemaVersion
    else {
      return .loaded(state: LimiterState(), sawMalformed: true)
    }

    var state = LimiterState()
    var sawMalformed = false

    state.confirmedRetentionSeconds = min(
      maxCooldownSeconds, max(0, decoded.confirmedRetentionSeconds ?? 60)
    )
    for (rawKey, timestamp) in decoded.confirmed {
      // Reject future timestamps before they can supersede valid defaults during the merge.
      guard let key = Key(storageKey: rawKey), timestamp.isFinite,
        timestamp <= now.timeIntervalSince1970 + maxFutureClockSkewSeconds
      else {
        sawMalformed = true
        continue
      }
      state.confirmed[key] = Date(timeIntervalSince1970: timestamp)
    }

    for (rawKey, rawEntry) in decoded.reservations {
      guard let key = Key(storageKey: rawKey),
        let token = UUID(uuidString: rawEntry.token),
        rawEntry.reservedAt.isFinite,
        rawEntry.expiresAt.isFinite,
        rawEntry.expiresAt > rawEntry.reservedAt
      else {
        sawMalformed = true
        continue
      }
      if let ownerPID = rawEntry.ownerPID, ownerPID <= 0 {
        sawMalformed = true
        continue
      }
      state.reservations[key] = ReservationEntry(
        token: token,
        reservedAt: Date(timeIntervalSince1970: rawEntry.reservedAt),
        expiresAt: Date(timeIntervalSince1970: rawEntry.expiresAt),
        ownerPID: rawEntry.ownerPID
      )
    }

    return .loaded(state: state, sawMalformed: sawMalformed)
  }

  private static func writeStateFile(
    _ state: LimiterState,
    to stateFileURL: URL
  ) -> Result<Void, Error> {
    if state.confirmed.isEmpty && state.reservations.isEmpty {
      let unlinkStatus = stateFileURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
        guard let ptr else {
          errno = EINVAL
          return -1
        }
        return Darwin.unlink(ptr)
      }
      if unlinkStatus == 0 || errno == ENOENT {
        return .success(())
      }
      return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
    }

    var confirmedPayload: [String: Double] = [:]
    confirmedPayload.reserveCapacity(state.confirmed.count)
    for (key, date) in state.confirmed {
      confirmedPayload[key.storageKey] = date.timeIntervalSince1970
    }

    var reservationsPayload: [String: PersistedReservation] = [:]
    reservationsPayload.reserveCapacity(state.reservations.count)
    for (key, entry) in state.reservations {
      reservationsPayload[key.storageKey] = PersistedReservation(
        token: entry.token.uuidString,
        reservedAt: entry.reservedAt.timeIntervalSince1970,
        expiresAt: entry.expiresAt.timeIntervalSince1970,
        ownerPID: entry.ownerPID
      )
    }

    let persisted = PersistedState(
      schemaVersion: currentSchemaVersion,
      confirmed: confirmedPayload,
      confirmedRetentionSeconds: state.confirmed.isEmpty ? nil : state.confirmedRetentionSeconds,
      reservations: reservationsPayload
    )

    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(persisted)
      guard data.count <= maxStateFileBytes else {
        return .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EFBIG)))
      }
      let parentDir = stateFileURL.deletingLastPathComponent()
      if !FileManager.default.fileExists(atPath: parentDir.path) {
        try FileManager.default.createDirectory(
          at: parentDir,
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
      }
      try WidgetSnapshotStore.writeAtomicallyRestrictive(
        data,
        to: stateFileURL,
        in: parentDir
      )
      return .success(())
    } catch {
      return .failure(error)
    }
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
  /// Optional routing reason code when tracker-profile routing was evaluated.
  public let routingReason: String?
  /// Optional matched tracker profile name (redacted).
  public let matchedProfileName: String?

  /// Creates a `RedactedAddTorrentResult`.
  public init(
    serverID: UUID,
    serverName: String,
    torrentID: String?,
    torrentName: String,
    isDuplicate: Bool,
    paused: Bool,
    ptSafeModeVerified: Bool,
    routingReason: String? = nil,
    matchedProfileName: String? = nil
  ) {
    self.serverID = serverID
    self.serverName = serverName
    self.torrentID = torrentID
    self.torrentName = torrentName
    self.isDuplicate = isDuplicate
    self.paused = paused
    self.ptSafeModeVerified = ptSafeModeVerified
    self.routingReason = routingReason
    self.matchedProfileName = matchedProfileName
  }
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

  // Keep tracker coverage and evaluation bound to the same rules in automation reports.
  private func currentReport(
    using backend: any TorrentBackend
  ) async throws -> ([Torrent], HitAndRunPolicy, [TrackerProfile]) {
    guard backend.engineKind == .qbittorrent else {
      let torrents = try await backend.getTorrents()
      return (torrents, store.loadHitAndRunPolicy(), store.loadTrackerProfiles())
    }
    let policy = store.loadHitAndRunPolicy()
    func readProfiles() throws -> [TrackerProfile] {
      if policy.isEnabled { return try store.loadTrackerProfilesStrict() ?? [] }
      return store.loadTrackerProfiles()
    }
    let profiles = try readProfiles()
    let torrents = try await reportTorrents(
      using: backend, policy: policy, trackerProfiles: profiles)
    guard policy == store.loadHitAndRunPolicy(),
      profiles == (try readProfiles())
    else { throw TransmissionRPCError.profileChanged }
    return (torrents, policy, profiles)
  }

  internal func reportTorrents(
    using backend: any TorrentBackend,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    requireCompleteTrackers: Bool = false
  ) async throws -> [Torrent] {
    guard backend.engineKind == .qbittorrent else {
      return try await backend.getTorrents()
    }
    let needsPolicyTrackers =
      policy.isEnabled
      && (!policy.trackerOverrides.isEmpty
        || trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID != nil }))
    guard needsPolicyTrackers || requireCompleteTrackers else {
      return try await backend.getTorrents()
    }
    if needsPolicyTrackers {
      if let qb = backend as? QBittorrentBackend {
        return try await qb.ruleReportTorrents()
      }
      let torrents = try await backend.getTorrents()
      return try await DaemonSafetyOperations.loadTargetsWithTrackers(
        torrents, using: backend, includePaused: true
      )
    }
    return try await completeTrackerTorrents(using: backend)
  }

  internal func completeTrackerTorrents(
    using backend: any TorrentBackend
  ) async throws -> [Torrent] {
    guard backend.engineKind == .qbittorrent else {
      return try await backend.getTorrents()
    }
    // The ordinary qB list probes only a subset of trackers. Read the inventory
    // once and verify every tracker without fetching unrelated inspector fields.
    if let qb = backend as? QBittorrentBackend {
      return try await qb.mobileErrorTorrents()
    }
    let rows = try await backend.getTorrents()
    return try await DaemonSafetyOperations.loadTargetsWithTrackers(
      rows, using: backend, includePaused: true
    )
  }

  /// Fetches live daemon status, PT Safe status, Turtle Mode state, and H&R timers.
  public func getStatus(server: String? = nil) async throws -> RedactedStatusReport {
    try await getStatus(server: server, timeout: nil)
  }

  /// Fetches live daemon status with an optional per-query timeout.
  public func getStatus(
    server: String? = nil,
    timeout: TimeInterval?
  ) async throws -> RedactedStatusReport {
    let profile = try resolveProfile(matching: server)
    return try await performRPC(profile: profile) {
      try await getStatusSnapshot(for: profile, timeout: timeout).report
    }
  }

  /// Structured error diagnosis report paired with category counts and observation timestamp.
  public struct ErrorDiagnosisBreakdown: Sendable {
    /// Existing redacted diagnosis report preserving JSON/CLI compatibility.
    public let report: RedactedErrorDiagnosisReport
    /// Total number of torrents reported by the server at observation time.
    public let totalTorrentCount: Int
    /// Count of errored torrents classified as tracker errors or warnings.
    public let trackerErrorCount: Int
    /// Count of errored torrents classified as local client/disk errors.
    public let localErrorCount: Int
    /// Timestamp when the server snapshot was observed.
    public let observedAt: Date
  }

  /// Structured H&R snapshot derived from daemon status and configured rules.
  public struct HitAndRunStatusSnapshot: Sendable {
    /// Underlying redacted status report from `getStatus`.
    public let report: RedactedStatusReport
    /// Count of torrents actively protected under the configured H&R policy.
    public let protectedCount: Int
    /// Total torrent count observed on the server.
    public let totalCount: Int
    /// Nearest remaining seeding duration in seconds among duration-constrained protected tasks.
    public let nearestRemainingSeconds: Int64?
    /// Redacted short obligation summary (duration or ratio delta) without task/tracker names.
    public let nearestObligationSummary: String?
    /// True when tracker-override-only rules could not be checked due to missing tracker metadata.
    public let hasIncompleteTrackerMetadata: Bool
    /// Timestamp when the snapshot was observed.
    public let observedAt: Date
  }

  struct MobileTransferSnapshot: Sendable {
    let observedAt: Date
    let uploadSpeedBytesPerSecond: Int64
    let downloadSpeedBytesPerSecond: Int64
    let activeTorrentCount: Int
    let totalTorrentCount: Int
    let isTurtleModeEnabled: Bool
  }

  // Match RemoteTransferBrowser's full sync without coupling rates to H&R inspection.
  func mobileTransferSnapshot(for profile: ServerProfile, timeout: TimeInterval) async throws
    -> MobileTransferSnapshot
  {
    let backend = await backend(for: profile)
    return try await Self.withOptionalTimeout(timeout) {
      var session = try await DaemonSafetyOperations.readSafetySession(
        using: backend, timeout: timeout)
      let configSession = await backend.sessionSyncState
      var response = try await backend.getTorrentDelta(target: .all)
      // An automatic retry can succeed against a different daemon session.
      let transferSession = await backend.sessionSyncState
      if transferSession != configSession {
        try Task.checkCancellation()
        session = try await DaemonSafetyOperations.readSafetySession(
          using: backend, timeout: timeout)
        guard await backend.sessionSyncState == transferSession else {
          throw TransmissionRPCError.decodingError("Inconsistent transfer snapshot")
        }
        // A qB tracker probe can reauthenticate after the main data was captured.
        if backend.engineKind == .qbittorrent {
          try Task.checkCancellation()
          response = try await backend.getTorrentDelta(target: .all)
          guard await backend.sessionSyncState == transferSession else {
            throw TransmissionRPCError.decodingError("Inconsistent transfer snapshot")
          }
        }
      }
      guard !response.hasUnresolvedIdentityChanges else {
        throw TransmissionRPCError.decodingError("Incomplete transfer snapshot")
      }
      let rows = response.torrents
      var upload: Int64? = 0
      var download: Int64? = 0
      var active = 0
      for row in rows {
        upload = row.telemetry.upload ? upload.map { $0 &+ row.rateUpload } : nil
        download = row.telemetry.download ? download.map { $0 &+ row.rateDownload } : nil
        if row.isActive { active += 1 }
      }
      let rates = response.rateAvailability
      guard let up = (rates.upload ? response.sessionStats?.uploadSpeed : nil) ?? upload,
        let down = (rates.download ? response.sessionStats?.downloadSpeed : nil) ?? download
      else {
        throw TransmissionRPCError.decodingError("Incomplete transfer rates")
      }
      return MobileTransferSnapshot(
        observedAt: nowProvider(),
        uploadSpeedBytesPerSecond: up,
        downloadSpeedBytesPerSecond: down,
        activeTorrentCount: active,
        totalTorrentCount: rows.count,
        isTurtleModeEnabled: session.altSpeedEnabled
      )
    }
  }

  internal struct StatusSnapshotResult: Sendable {
    let report: RedactedStatusReport
    let observedAt: Date
    let torrents: [Torrent]
    let sessionConfig: SessionConfig
  }

  internal func getStatusSnapshot(
    for profile: ServerProfile,
    timeout: TimeInterval?,
    rules: (policy: HitAndRunPolicy, profiles: [TrackerProfile])? = nil
  ) async throws -> StatusSnapshotResult {
    let resolvedBackend = await backend(for: profile)
    // Sequential RPC calls ensure HTTP 409 / SID session negotiation coalesces cleanly.
    let (config, speeds, inventory) = try await Self.withOptionalTimeout(timeout) {
      let fetchedConfig: SessionConfig
      let fetchedSpeeds: SessionTransferSpeeds
      if let timeout, timeout.isFinite, timeout > 0 {
        fetchedConfig = try await DaemonSafetyOperations.readSafetySession(
          using: resolvedBackend, timeout: timeout)
        fetchedSpeeds = try await resolvedBackend.getTransferSpeeds(timeout: timeout)
      } else {
        fetchedConfig = try await resolvedBackend.getSession()
        fetchedSpeeds = try await resolvedBackend.getTransferSpeeds()
      }
      if let rules {
        let torrents = try await reportTorrents(
          using: resolvedBackend, policy: rules.policy, trackerProfiles: rules.profiles)
        return (fetchedConfig, fetchedSpeeds, (torrents, rules.policy, rules.profiles))
      }
      let current = try await currentReport(using: resolvedBackend)
      return (fetchedConfig, fetchedSpeeds, current)
    }
    let (torrents, policy, trackerProfiles) = inventory

    let pausedCount = torrents.filter { $0.status.isPaused }.count
    let totalCount = torrents.count
    let activeCount = max(0, totalCount - pausedCount)
    let consistentStats = SessionStats(
      activeTorrentCount: activeCount,
      downloadSpeed: speeds.downloadSpeed,
      pausedTorrentCount: pausedCount,
      torrentCount: totalCount,
      uploadSpeed: speeds.uploadSpeed
    )

    let observedAt = nowProvider()
    let snapshot = WidgetStatusSnapshot.build(
      profile: profile,
      sessionStats: consistentStats,
      sessionConfig: config,
      torrents: torrents,
      hitAndRunPolicy: policy,
      trackerProfiles: trackerProfiles,
      isConnected: true,
      now: observedAt
    )

    let report = RedactedStatusReport(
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
    return StatusSnapshotResult(
      report: report,
      observedAt: observedAt,
      torrents: torrents,
      sessionConfig: config
    )
  }

  /// Performs a strictly read-only PT Safe Mode assessment without modifying daemon settings.
  public func assessPTSafetyReadOnly(
    server: String? = nil,
    timeout: TimeInterval = 10
  ) async throws -> (assessment: PTSafeModeAssessment, observedAt: Date) {
    let profile = try resolveProfile(matching: server)
    return try await assessPTSafetyReadOnly(for: profile, timeout: timeout)
  }

  internal func assessPTSafetyReadOnly(
    for profile: ServerProfile,
    timeout: TimeInterval = 10
  ) async throws -> (assessment: PTSafeModeAssessment, observedAt: Date) {
    let resolvedBackend = await backend(for: profile)
    let observedAt = nowProvider()
    let session = try await Self.withOptionalTimeout(timeout) {
      try await DaemonSafetyOperations.withProfileBinding(for: resolvedBackend) {
        try await DaemonSafetyOperations.readSafetySession(
          using: resolvedBackend,
          timeout: timeout
        )
      }
    }
    let assessment = PTSafeModeEvaluator.evaluate(
      session: session,
      capabilities: resolvedBackend.capabilities,
      engine: profile.engine,
      policyEnabled: store.isPTSafeModeEnabled(),
      checkedAt: observedAt
    )
    return (assessment, observedAt)
  }

  /// Evaluates H&R protection counts and nearest obligation derived from `getStatus` data.
  public func evaluateHitAndRunSnapshot(
    server: String? = nil,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    locale: String? = nil,
    timeout: TimeInterval? = nil
  ) async throws -> HitAndRunStatusSnapshot {
    let profile = try resolveProfile(matching: server)
    return try await performRPC(profile: profile) {
      try await evaluateHitAndRunSnapshot(
        for: profile,
        policy: policy,
        trackerProfiles: trackerProfiles,
        locale: locale,
        timeout: timeout
      )
    }
  }

  internal func evaluateHitAndRunSnapshot(
    for profile: ServerProfile,
    policy: HitAndRunPolicy,
    trackerProfiles: [TrackerProfile],
    locale: String? = nil,
    timeout: TimeInterval? = nil
  ) async throws -> HitAndRunStatusSnapshot {
    let snapshot = try await getStatusSnapshot(
      for: profile,
      timeout: timeout,
      rules: (policy, trackerProfiles)
    )
    let evaluations = snapshot.torrents.map {
      (torrent: $0, evaluation: policy.evaluate(for: $0, trackerProfiles: trackerProfiles))
    }
    // Older qBittorrent inventories omit seeding time. A missing duration can
    // change protection or the remaining obligation, even when the ratio is known.
    if evaluations.contains(where: {
      !$0.torrent.telemetry.seedingTime && $0.evaluation.isProtected
        && $0.evaluation.requiredSeedSeconds != nil
    }) {
      throw TransmissionRPCError.decodingError("Missing seeding time")
    }
    let protectedEvaluations = evaluations.filter(\.evaluation.isProtected).map(\.evaluation)
    let protectedCount = protectedEvaluations.count

    let nearestTimed =
      protectedEvaluations
      .filter { $0.requiredSeedSeconds != nil && !$0.isDurationMet }
      .min { $0.remainingSeedSeconds < $1.remainingSeedSeconds }
    let nearestRemainingSeconds = nearestTimed?.remainingSeedSeconds

    let localizedSummary: () -> String? = {
      if let nearestTimed, nearestTimed.appliedRule?.conditionMode == .both,
        !nearestTimed.isRatioMet
      {
        return nearestTimed.shortRemainingSummary
      }
      if let nearestDuration = nearestRemainingSeconds {
        let formatted = Formatters.hoursDuration(nearestDuration)
        return formatted.isEmpty ? nil : formatted
      } else if let ratioCandidate =
        protectedEvaluations
        .filter({ $0.requiredRatio != nil && !$0.isRatioMet })
        .min(by: { $0.remainingRatio < $1.remainingRatio })
      {
        let summary = ratioCandidate.shortRemainingSummary
        return summary.isEmpty ? nil : summary
      } else {
        return nil
      }
    }

    let nearestObligationSummary: String?
    if let locale,
      let mode = AppLanguageMode(rawValue: L10n.normalizeLocale(locale)),
      mode != .system
    {
      nearestObligationSummary = L10n.withLanguageMode(mode) { localizedSummary() }
    } else {
      nearestObligationSummary = localizedSummary()
    }

    let hasApplicableOverrides =
      policy.isEnabled
      && (!policy.trackerOverrides.isEmpty
        || trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID != nil }))
    let hasIncompleteTrackerMetadata =
      hasApplicableOverrides
      && snapshot.torrents.contains(where: {
        !$0.telemetry.trackerStats
          || !$0.trackerStats.allSatisfy(DaemonSafetyOperations.hasTrackerHost)
      })

    return HitAndRunStatusSnapshot(
      report: snapshot.report,
      protectedCount: protectedCount,
      totalCount: snapshot.report.totalTorrentCount,
      nearestRemainingSeconds: nearestRemainingSeconds,
      nearestObligationSummary: nearestObligationSummary,
      hasIncompleteTrackerMetadata: hasIncompleteTrackerMetadata,
      observedAt: snapshot.observedAt
    )
  }

  /// Fetches daemon error diagnoses along with aggregate tracker/local counts and total task count.
  public func diagnoseErrorsWithBreakdown(
    server: String? = nil,
    locale: String = L10n.currentLocale,
    timeout: TimeInterval? = nil
  ) async throws -> ErrorDiagnosisBreakdown {
    let profile = try resolveProfile(matching: server)
    return try await performRPC(profile: profile) {
      try await diagnoseErrorsWithBreakdown(for: profile, locale: locale, timeout: timeout)
    }
  }

  internal func diagnoseErrorsWithBreakdown(
    for profile: ServerProfile,
    torrentIDs: [String]? = nil,
    locale: String = L10n.currentLocale,
    timeout: TimeInterval? = nil,
    requireCompleteTrackers: Bool = true
  ) async throws -> ErrorDiagnosisBreakdown {
    let resolvedBackend = await backend(for: profile)
    let torrents = try await Self.withOptionalTimeout(timeout) {
      guard requireCompleteTrackers else {
        return try await resolvedBackend.getTorrents()
      }
      return try await self.completeTrackerTorrents(using: resolvedBackend)
    }
    let observedAt = nowProvider()

    let targetTorrents: [Torrent]
    if let torrentIDs, !torrentIDs.isEmpty {
      let resolved = Self.resolveTorrents(matching: torrentIDs, in: torrents)
      targetTorrents = resolved.matched.filter(\.hasError)
    } else {
      targetTorrents = torrents.filter(\.hasError)
    }

    let normalizedLocale = L10n.normalizeLocale(locale)
    var diagnoses: [RedactedTorrentErrorDiagnosis] = []
    diagnoses.reserveCapacity(targetTorrents.count)
    var localErrorCount = 0
    var trackerErrorCount = 0

    for torrent in targetTorrents {
      let rawMessage =
        torrent.displayErrorMessage ?? L10n.string("Unknown error", locale: normalizedLocale)
      let redactedMessage = SensitiveTextRedactor.redactSensitiveText(rawMessage)
      let matched = errorDictionary.diagnose(rawError: redactedMessage, locale: normalizedLocale)
      if torrent.error == 3 {
        localErrorCount += 1
      } else {
        trackerErrorCount += 1
      }
      diagnoses.append(
        RedactedTorrentErrorDiagnosis(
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
      )
    }

    let report = RedactedErrorDiagnosisReport(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      errorCount: diagnoses.count,
      diagnoses: diagnoses
    )
    return ErrorDiagnosisBreakdown(
      report: report,
      totalTorrentCount: torrents.count,
      trackerErrorCount: trackerErrorCount,
      localErrorCount: localErrorCount,
      observedAt: observedAt
    )
  }

  /// Timeout error emitted when a bounded read-only automation query exceeds its deadline.
  internal struct QueryTimeoutError: Error, Sendable {}

  internal static func withOptionalTimeout<T: Sendable>(
    _ timeout: TimeInterval?,
    operation: @Sendable @escaping () async throws -> T
  ) async throws -> T {
    guard let timeout, timeout.isFinite, timeout > 0 else {
      return try await operation()
    }
    return try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask {
        try await operation()
      }
      group.addTask {
        try await Task.sleep(for: .seconds(timeout))
        throw QueryTimeoutError()
      }
      guard let result = try await group.next() else {
        group.cancelAll()
        throw QueryTimeoutError()
      }
      group.cancelAll()
      return result
    }
  }

  /// Lists torrents matching `filter` with all names, errors, and tracker hosts redacted.
  public func listTorrents(
    server: String? = nil,
    filter: TorrentListFilter = TorrentListFilter()
  ) async throws -> RedactedTorrentListReport {
    try await listTorrents(
      server: server,
      filter: filter,
      onEvaluateHitAndRun: nil,
      onBuildSummary: nil
    )
  }

  internal func listTorrents(
    server: String? = nil,
    filter: TorrentListFilter = TorrentListFilter(),
    onEvaluateHitAndRun: (@Sendable () -> Void)? = nil,
    onBuildSummary: (@Sendable () -> Void)? = nil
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
    let (torrents, policy, trackerProfiles) = try await performRPC(profile: profile) {
      try await currentReport(using: backend)
    }

    let hasStatusFilter = normalizedStatus != nil && normalizedStatus != .all
    let hasSearchFilter = !(searchFilter?.isEmpty ?? true)
    let hasAnyFilter =
      hasStatusFilter
      || filter.hasError != nil
      || filter.minSizeBytes != nil
      || filter.maxSizeBytes != nil
      || trackerFilter != nil
      || hasSearchFilter
      || normalizedHNR != nil

    var returned: [RedactedTorrentSummary] = []
    returned.reserveCapacity(min(torrents.count, max(0, filter.limit)))
    var totalMatchingCount = 0

    if !hasAnyFilter {
      totalMatchingCount = torrents.count
      if filter.limit > 0 {
        for torrent in torrents.prefix(filter.limit) {
          onEvaluateHitAndRun?()
          let evaluation = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
          onBuildSummary?()
          returned.append(Self.makeTorrentSummary(torrent, evaluation: evaluation))
        }
      }
    } else {
      for torrent in torrents {
        if let normalizedStatus,
          !Self.matchesStatusFilter(torrent, filter: normalizedStatus)
        {
          continue
        }
        if let hasError = filter.hasError, torrent.hasError != hasError {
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

        var evaluation: HitAndRunEvaluation?
        if let normalizedHNR {
          onEvaluateHitAndRun?()
          let evaluated = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
          guard evaluated.status == normalizedHNR else { continue }
          evaluation = evaluated
        }

        totalMatchingCount += 1
        if returned.count < filter.limit {
          let resolvedEvaluation: HitAndRunEvaluation
          if let evaluation {
            resolvedEvaluation = evaluation
          } else {
            onEvaluateHitAndRun?()
            resolvedEvaluation = policy.evaluate(for: torrent, trackerProfiles: trackerProfiles)
          }
          onBuildSummary?()
          returned.append(Self.makeTorrentSummary(torrent, evaluation: resolvedEvaluation))
        }
      }
    }

    return RedactedTorrentListReport(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      totalMatchingCount: totalMatchingCount,
      returnedCount: returned.count,
      truncated: totalMatchingCount > returned.count,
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
    return try await performRPC(profile: profile) {
      try await diagnoseErrorsWithBreakdown(
        for: profile,
        torrentIDs: torrentIDs,
        locale: locale,
        timeout: nil,
        requireCompleteTrackers: false
      ).report
    }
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
    let (torrents, policy, trackerProfiles) = try await performRPC(profile: profile) {
      try await currentReport(using: backend)
    }
    let report = SeedingReclaimer.evaluate(
      torrents: torrents,
      hitAndRunPolicy: policy,
      criteria: criteria,
      now: nowProvider(),
      trackerProfiles: trackerProfiles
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

    try Task.checkCancellation()
    let reservation = try await rateLimiter.reserveBatch(
      profileID: profile.id,
      torrentIDs: targetIDs,
      nowProvider: nowProvider
    )

    if !reservation.allowed.isEmpty {
      if Task.isCancelled {
        await rateLimiter.releaseReservation(reservation, nowProvider: nowProvider)
        throw CancellationError()
      }
      do {
        try await performRPC(profile: profile) {
          try await backend.reannounceTorrents(ids: reservation.allowed)
        }
      } catch {
        await rateLimiter.releaseReservation(reservation, nowProvider: nowProvider)
        throw error
      }
      await rateLimiter.commitReservation(reservation, nowProvider: nowProvider)
    }

    return RedactedReannounceResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      reannouncedIDs: reservation.allowed.map(\.rawValue),
      skippedCooldown: reservation.skipped.map {
        RedactedSkippedCooldown(
          torrentID: $0.id.rawValue,
          retryAfterSeconds: $0.retryAfterSeconds
        )
      },
      missingIDs: missingIDs,
      truncatedCount: reservation.truncatedCount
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
      guard let action else {
        return try await backend.getSession()
      }
      do {
        return try await DaemonSafetyOperations.applyTurtleMode(action: action, using: backend)
      } catch DaemonSafetyOperations.TurtleModeError.invalidLimits {
        throw PurePTAutomationError.invalidTurtleModeLimits
      }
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
    var policy = store.loadHitAndRunPolicy()
    let shouldSpareProtected =
      policy.isEnabled && !(includeProtected && policy.allowExternalPauseOfProtected)
    var trackerProfiles = shouldSpareProtected ? try store.loadTrackerProfilesStrict() ?? [] : []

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

    let verifiedTargets: [Torrent]
    if backend.engineKind == .qbittorrent,
      trackerProfiles.contains(where: { $0.linkedHitAndRunOverrideID != nil })
    {
      verifiedTargets = try await performRPC(profile: profile) {
        try await DaemonSafetyOperations.loadTargetsWithTrackers(targets, using: backend)
      }
      policy = store.loadHitAndRunPolicy()
      trackerProfiles = try store.loadTrackerProfilesStrict() ?? []
    } else {
      verifiedTargets = targets
    }
    let partition = DaemonSafetyOperations.partitionForPause(
      targets: verifiedTargets,
      policy: policy,
      includeProtected: includeProtected,
      trackerProfiles: trackerProfiles
    )
    let toPauseIDs = partition.pausable.map(\.id)
    let alreadyPausedIDs = partition.alreadyPaused.map(\.id.rawValue)
    let blockedProtected = partition.blockedProtected.map { item in
      RedactedBlockedProtectedTorrent(
        torrentID: item.torrent.id.rawValue,
        torrentName: SensitiveTextRedactor.redactSensitiveText(item.torrent.name),
        remainingSummary: SensitiveTextRedactor.redactSensitiveText(
          item.evaluation.shortRemainingSummary
        )
      )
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
    labels: [String] = [],
    category: String? = nil,
    routeByTracker: Bool = false
  ) async throws -> RedactedAddTorrentResult {
    let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedSource.isEmpty else {
      throw PurePTAutomationError.invalidArguments("Torrent source cannot be empty.")
    }

    let trimmedDir = downloadDir?.trimmingCharacters(in: .whitespacesAndNewlines)
    let explicitDir = (trimmedDir?.isEmpty == false) ? trimmedDir : nil
    let normalizedLabels = TorrentLabelUtility.normalizeList(labels)
    let explicitCategory = TorrentCategoryUtility.normalizeName(category)
    if let trimmedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmedCategory.isEmpty,
      explicitCategory == nil
    {
      throw PurePTAutomationError.invalidArguments("Category name cannot contain newlines.")
    }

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

    let profile: ServerProfile
    let effectiveDir: String?
    let effectiveCategory: String?
    let effectivePaused: Bool
    let effectiveLabelsInput: [String]
    let routingReasonCode: String?
    let matchedProfileName: String?
    let lockedBinding: ImportTargetBinding?
    let hadPersistedProfiles: Bool

    if routeByTracker || explicitCategory != nil {
      let allServers: [ServerProfile]
      do {
        let persisted = try store.loadStoredProfilesStrict()
        hadPersistedProfiles = !persisted.isEmpty
        allServers = hadPersistedProfiles ? persisted : [.defaultLocal]
      } catch {
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        throw PurePTAutomationError.routingHeld(
          detail: "Import held: could not load server profiles safely (\(detail))."
        )
      }
      let holdState = RestoreSafetyHoldState.load(from: store.userDefaultsBox.defaults)
      let heldServerIDs = Set(allServers.filter { holdState.isProfileHeld($0.id) }.map(\.id))
      let fallbackID = store.activeProfileID(in: allServers)
      let fallback = allServers.first(where: { $0.id == fallbackID }) ?? allServers[0]
      let trackerProfiles: [TrackerProfile]
      let trackerInputs: [String]
      if routeByTracker {
        do {
          trackerProfiles = (try store.loadTrackerProfilesStrict()) ?? []
        } catch {
          let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
          throw PurePTAutomationError.routingHeld(
            detail: "Import held: could not load tracker profiles safely (\(detail))."
          )
        }
        if let parsedTorrent {
          trackerInputs = ImportRoutingResolver.extractTrackerHosts(from: parsedTorrent)
        } else {
          trackerInputs = ImportRoutingResolver.extractTrackerHosts(fromSource: trimmedSource)
        }
      } else {
        trackerProfiles = []
        trackerInputs = []
      }
      let decision = ImportRoutingResolver.resolve(
        ImportRoutingRequest(
          entryPoint: .cli,
          trackerInputs: trackerInputs,
          explicitServerQuery: server,
          explicitDownloadDir: explicitDir,
          explicitCategory: explicitCategory,
          explicitLabels: normalizedLabels,
          explicitPaused: paused ? true : nil,
          defaultPaused: paused,
          enableTrackerProfileRouting: routeByTracker,
          fallbackServer: fallback,
          servers: allServers,
          trackerProfiles: trackerProfiles,
          hitAndRunPolicy: store.loadHitAndRunPolicy(),
          heldServerIDs: heldServerIDs,
          categoryCapability: { $0.capabilities.supportsCategories ? .supported : .unsupported }
        )
      )
      switch decision {
      case .held(let hold):
        throw PurePTAutomationError.routingHeld(detail: hold.reason.localizedDescription)
      case .ready(let plan):
        let currentHoldState = RestoreSafetyHoldState.load(from: store.userDefaultsBox.defaults)
        guard !currentHoldState.isProfileHeld(plan.targetServer.id) else {
          throw PurePTAutomationError.routingHeld(
            detail: ImportRoutingHoldReason.unavailableServer(
              description: L10n.format("%@ is held for restore review", plan.targetServer.name)
            ).localizedDescription
          )
        }
        let hydrated: ServerProfile
        do {
          hydrated = try store.resolveProfile(id: plan.targetServer.id)
        } catch let error as PurePTStoreError {
          throw PurePTAutomationError.storeError(error)
        }
        // Check that metadata/endpoint/presets didn't change between plan resolution and hydration.
        // Note: `plan.targetServer` was unhydrated (empty password), so compare with hydrated.
        var unhydratedLive = hydrated
        unhydratedLive.password = plan.targetServer.password
        guard plan.binding.matches(liveProfile: unhydratedLive) else {
          throw PurePTAutomationError.routingHeld(
            detail: ImportRoutingHoldReason.serverRevisionChanged.localizedDescription
          )
        }
        profile = hydrated
        effectiveDir = plan.downloadDir
        effectiveCategory = plan.category
        effectivePaused = plan.paused
        effectiveLabelsInput = plan.labels
        routingReasonCode = plan.reason.diagnosticCode
        matchedProfileName = plan.matchedProfile.map {
          SensitiveTextRedactor.redactSensitiveText($0.displayName)
        }
        lockedBinding = ImportTargetBinding(
          serverID: hydrated.id,
          engine: hydrated.engine,
          endpointKey: hydrated.normalizedEndpointKey,
          serverRevisionKey: ImportRoutingResolver.serverRevisionKey(for: hydrated),
          downloadDir: plan.downloadDir,
          category: plan.category,
          labels: plan.labels,
          paused: plan.paused,
          matchedProfileID: plan.matchedProfile?.id
        )
      }
    } else {
      profile = try resolveProfile(matching: server)
      effectiveDir = explicitDir
      effectiveCategory = nil
      effectivePaused = paused
      effectiveLabelsInput = normalizedLabels
      routingReasonCode = nil
      matchedProfileName = nil
      lockedBinding = nil
      hadPersistedProfiles = false
    }

    let backend = await backend(for: profile)
    let routingLatch = RoutingSubmissionLatch()
    let submissionCheck: TorrentAddCheck? = lockedBinding.map { binding in
      let store = self.store
      let requiresPersisted = hadPersistedProfiles
      return {
        if routingLatch.isInvalidated {
          return false
        }
        if Task.isCancelled {
          return false
        }
        let stillValid = Self.isLockedBindingCurrent(
          binding,
          in: store,
          requiresPersistedProfile: requiresPersisted
        )
        if !stillValid {
          routingLatch.invalidate()
        }
        return stillValid
      }
    }
    let ptSafeRequired = !effectivePaused && store.isPTSafeModeEnabled()

    let sessionConfig: SessionConfig?
    if ptSafeRequired {
      let verifiedConfig = try await performRoutedRPC(
        profile: profile,
        submissionCheck: submissionCheck,
        routingLatch: routingLatch
      ) {
        try await DaemonSafetyOperations.verifyOrEnforcePTSafeMode(using: backend)
      }
      guard verifiedConfig.isPTSafe else {
        throw PurePTAutomationError.ptSafeModeBlocked(
          serverName: profile.name,
          unsafeProtocols: verifiedConfig.unsafeProtocols
        )
      }
      sessionConfig = verifiedConfig
    } else if profile.engine == .transmission && !effectiveLabelsInput.isEmpty {
      sessionConfig = try await performRoutedRPC(
        profile: profile,
        submissionCheck: submissionCheck,
        routingLatch: routingLatch
      ) {
        try await backend.getSession()
      }
    } else {
      sessionConfig = nil
    }

    if let lockedBinding {
      guard
        !routingLatch.isInvalidated,
        Self.isLockedBindingCurrent(
          lockedBinding,
          in: store,
          requiresPersistedProfile: hadPersistedProfiles
        )
      else {
        routingLatch.invalidate()
        throw PurePTAutomationError.routingHeld(
          detail: ImportRoutingHoldReason.serverRevisionChanged.localizedDescription
        )
      }
    }

    let supportsLabels = sessionConfig?.supportsLabels ?? true
    let supportsLabelsOnAdd = sessionConfig?.supportsLabelsOnAdd ?? true
    let effectiveLabels = supportsLabels ? effectiveLabelsInput : []
    let addLabels = supportsLabelsOnAdd ? effectiveLabels : []
    let pendingLabels = supportsLabelsOnAdd ? [] : effectiveLabels
    let addCategory =
      profile.capabilities.supportsCategories
      ? TorrentCategoryUtility.normalizeName(effectiveCategory)
      : nil

    let addResult = try await performRoutedRPC(
      profile: profile,
      submissionCheck: submissionCheck,
      routingLatch: routingLatch
    ) {
      if let parsedTorrent {
        return try await backend.addTorrent(
          metainfoBase64: parsedTorrent.metainfoBase64,
          downloadDir: effectiveDir,
          paused: effectivePaused,
          labels: addLabels,
          category: addCategory,
          autoManaged: nil,
          filesUnwanted: [],
          canSubmit: submissionCheck
        )
      }
      return try await backend.addTorrent(
        filenameOrMagnet: trimmedSource,
        downloadDir: effectiveDir,
        paused: effectivePaused,
        labels: addLabels,
        category: addCategory,
        autoManaged: nil,
        canSubmit: submissionCheck
      )
    }

    let rawDisplayTorrentName =
      addResult.name.isEmpty ? (parsedTorrent?.name ?? "Torrent") : addResult.name
    let displayTorrentName = SensitiveTextRedactor.redactTorrentSourceName(
      rawDisplayTorrentName,
      matchesSource: trimmedSource
    )

    if !addResult.isDuplicate && !pendingLabels.isEmpty {
      do {
        try await backend.setTorrentLabels(ids: [addResult.id], labels: pendingLabels)
      } catch let error as PurePTAutomationError {
        throw error
      } catch {
        let rawDetail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        throw PurePTAutomationError.labelAssignmentFailed(
          serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
          torrentName: SensitiveTextRedactor.redactSensitiveText(displayTorrentName),
          detail: SensitiveTextRedactor.redactSensitiveText(rawDetail)
        )
      }
    }

    let reportedTorrentID: String? =
      (profile.engine == .qbittorrent && addResult.id.isFallbackTransmissionID)
      ? nil
      : SensitiveTextRedactor.redactSensitiveText(addResult.id.rawValue)

    return RedactedAddTorrentResult(
      serverID: profile.id,
      serverName: SensitiveTextRedactor.redactSensitiveText(profile.name),
      torrentID: reportedTorrentID,
      torrentName: SensitiveTextRedactor.redactSensitiveText(displayTorrentName),
      isDuplicate: addResult.isDuplicate,
      paused: effectivePaused,
      ptSafeModeVerified: ptSafeRequired,
      routingReason: routingReasonCode,
      matchedProfileName: matchedProfileName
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

  internal func backend(for profile: ServerProfile) async -> any TorrentBackend {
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
      let profile = try store.resolveProfile(matching: query)
      let hold = RestoreSafetyHoldState.load(from: store.userDefaultsBox.defaults)
      guard !hold.isProfileHeld(profile.id) else {
        throw PurePTAutomationError.invalidArguments(
          L10n.string("Paused after restore. Review connection settings before reconnecting."))
      }
      return profile
    } catch let error as PurePTStoreError {
      throw PurePTAutomationError.storeError(error)
    }
  }

  private final class RoutingSubmissionLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidated = false

    var isInvalidated: Bool {
      lock.lock()
      defer { lock.unlock() }
      return invalidated
    }

    func invalidate() {
      lock.lock()
      invalidated = true
      lock.unlock()
    }
  }

  private static func isLockedBindingCurrent(
    _ binding: ImportTargetBinding,
    in store: PurePTStore,
    requiresPersistedProfile: Bool
  ) -> Bool {
    let liveHold = RestoreSafetyHoldState.load(from: store.userDefaultsBox.defaults)
    guard !liveHold.isProfileHeld(binding.serverID) else { return false }
    do {
      let liveProfile = try store.resolveProfile(
        id: binding.serverID,
        allowDefaultFallback: !requiresPersistedProfile
      )
      return binding.matches(liveProfile: liveProfile)
    } catch {
      return false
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

  private func performRoutedRPC<T: Sendable>(
    profile: ServerProfile,
    submissionCheck: TorrentAddCheck?,
    routingLatch: RoutingSubmissionLatch,
    operation: () async throws -> T
  ) async throws -> T {
    do {
      if let submissionCheck {
        return try await BackendProfileBinding.withSubmissionCheck(submissionCheck) {
          try await operation()
        }
      }
      return try await operation()
    } catch let error as PurePTAutomationError {
      throw error
    } catch {
      if routingLatch.isInvalidated {
        throw PurePTAutomationError.routingHeld(
          detail: ImportRoutingHoldReason.serverRevisionChanged.localizedDescription
        )
      }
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

  internal enum NormalizedStatusFilter {
    case all, active, downloading, seeding, paused, verifying, error

    var requiresStatusEvidence: Bool {
      switch self {
      case .downloading, .seeding, .paused, .verifying:
        return true
      case .all, .active, .error:
        return false
      }
    }
  }

  internal static func parseStatusFilter(_ raw: String?) throws -> NormalizedStatusFilter? {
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

  internal static func parseHitAndRunFilter(_ raw: String?) throws -> HitAndRunStatus? {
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

  internal static func matchesStatusFilter(
    _ torrent: Torrent,
    filter: NormalizedStatusFilter
  ) -> Bool {
    if filter.requiresStatusEvidence && !torrent.telemetry.status {
      return false
    }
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

  internal static func makeTorrentSummary(
    _ torrent: Torrent,
    evaluation: HitAndRunEvaluation
  ) -> RedactedTorrentSummary {
    let statusTag: String
    if !torrent.telemetry.status {
      statusTag = "unknown"
    } else {
      switch torrent.status {
      case .stopped: statusTag = "paused"
      case .checkWait, .check: statusTag = "verifying"
      case .downloadWait, .download: statusTag = "downloading"
      case .seedWait, .seed: statusTag = "seeding"
      }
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
