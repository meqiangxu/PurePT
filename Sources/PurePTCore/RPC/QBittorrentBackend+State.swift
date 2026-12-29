import Foundation

extension QBittorrentBackend {
  /// Connection and origin snapshot captured before issuing an HTTP request.
  struct ProfileSnapshot: Sendable {
    let profile: ServerProfile
    let epoch: UInt64
    let baseURL: URL
    let originHeader: String?
  }

  /// Session cookie, authentication epoch, rotation counter, and login handshake state.
  struct SessionAuthState {
    var sessionCookie: SessionCookie?
    var authenticatedEpoch: UInt64?
    var authGeneration: UInt64 = 0
    var sessionRotationCount = 0
    var activeLoginHandshake: LoginHandshake?

    var syncState: BackendSessionSyncState {
      BackendSessionSyncState(
        sessionID: sessionCookie?.value,
        rotationCount: sessionRotationCount
      )
    }

    func activeCookie(forEpoch epoch: UInt64) -> SessionCookie? {
      (authenticatedEpoch == epoch) ? sessionCookie : nil
    }

    mutating func recordLogin(cookie: SessionCookie?, epoch: UInt64) {
      sessionCookie = cookie
      authenticatedEpoch = epoch
      authGeneration &+= 1
    }

    @discardableResult
    mutating func refreshCookieIfCurrent(
      _ refreshedCookie: SessionCookie,
      previousCookie: SessionCookie,
      epoch: UInt64,
      expectedAuthGeneration: UInt64
    ) -> Bool {
      guard
        authenticatedEpoch == epoch,
        authGeneration == expectedAuthGeneration,
        refreshedCookie != previousCookie
      else {
        return false
      }
      sessionCookie = refreshedCookie
      authGeneration &+= 1
      return true
    }

    mutating func invalidateForReauth(bumpRotationCount: Bool) {
      sessionCookie = nil
      authenticatedEpoch = nil
      if bumpRotationCount {
        sessionRotationCount += 1
      }
    }

    @discardableResult
    mutating func takeActiveHandshake() -> LoginHandshake? {
      defer { activeLoginHandshake = nil }
      return activeLoginHandshake
    }

    mutating func reset() -> LoginHandshake? {
      sessionCookie = nil
      authenticatedEpoch = nil
      authGeneration &+= 1
      return takeActiveHandshake()
    }
  }

  final class LoginHandshake: @unchecked Sendable {
    private enum WaiterState {
      case cancelled
      case waiting(CheckedContinuation<Void, Error>)
    }

    let epoch: UInt64
    private let lock = NSLock()
    private var completed = false
    private var result: Result<Void, Error>?
    private var waiters: [UUID: WaiterState] = [:]

    init(epoch: UInt64) {
      self.epoch = epoch
    }

    func wait() async throws {
      try Task.checkCancellation()
      let waiterID = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          lock.lock()
          if completed, let result {
            lock.unlock()
            continuation.resume(with: result)
            return
          }
          if case .cancelled = waiters.removeValue(forKey: waiterID) {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          waiters[waiterID] = .waiting(continuation)
          lock.unlock()
        }
      } onCancel: {
        cancelWaiter(id: waiterID)
      }
      try Task.checkCancellation()
    }

    private func cancelWaiter(id: UUID) {
      lock.lock()
      if completed {
        lock.unlock()
        return
      }
      switch waiters.removeValue(forKey: id) {
      case .waiting(let continuation):
        lock.unlock()
        continuation.resume(throwing: CancellationError())
      case .cancelled, nil:
        waiters[id] = .cancelled
        lock.unlock()
      }
    }

    func finish(with result: Result<Void, Error>) {
      lock.lock()
      guard !completed else {
        lock.unlock()
        return
      }
      completed = true
      self.result = result
      let states = Array(waiters.values)
      waiters.removeAll()
      lock.unlock()
      for state in states {
        if case .waiting(let continuation) = state {
          continuation.resume(with: result)
        }
      }
    }
  }

  final class SyncSlotWaiter: @unchecked Sendable {
    private enum State {
      case pending
      case waiting(CheckedContinuation<Void, Error>)
      case granted
      case cancelled
    }

    private let lock = NSLock()
    private var state: State = .pending

    var wasGranted: Bool {
      lock.withLock {
        if case .granted = state {
          return true
        }
        return false
      }
    }

    func wait() async throws {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          lock.lock()
          switch state {
          case .pending:
            if Task.isCancelled {
              state = .cancelled
              lock.unlock()
              continuation.resume(throwing: CancellationError())
              return
            }
            state = .waiting(continuation)
            lock.unlock()

          case .granted:
            lock.unlock()
            continuation.resume()

          case .cancelled, .waiting:
            lock.unlock()
            continuation.resume(throwing: CancellationError())
          }
        }
      } onCancel: {
        cancel()
      }
    }

    func tryGrant() -> Bool {
      lock.lock()
      switch state {
      case .pending:
        state = .granted
        lock.unlock()
        return true

      case .waiting(let continuation):
        state = .granted
        lock.unlock()
        continuation.resume()
        return true

      case .granted, .cancelled:
        lock.unlock()
        return false
      }
    }

    func cancel() {
      lock.lock()
      switch state {
      case .pending:
        state = .cancelled
        lock.unlock()

      case .waiting(let continuation):
        state = .cancelled
        lock.unlock()
        continuation.resume(throwing: CancellationError())

      case .granted, .cancelled:
        lock.unlock()
      }
    }
  }

  /// Cached tracker snapshot and fetch timestamp keyed by torrent infohash.
  struct CachedTrackersEntry: Sendable {
    let trackers: [TrackerStat]
    let fetchedAt: Date
    var healthInvalidated = false

    // A transfer state change invalidates announce results, but the same tracker
    // identities can still drive H&R rules until the next bounded probe.
    func snapshotTrackers(forRules: Bool) -> [TrackerStat]? {
      guard healthInvalidated else { return trackers }
      guard forRules else { return nil }
      return trackers.map {
        TrackerStat(id: $0.id, announce: $0.announce, host: $0.host, tier: $0.tier)
      }
    }
  }

  /// Tracks cancellation across a single `sync/maindata` full-snapshot chain.
  ///
  /// A full snapshot starts a new chain. Probes still running on the old chain must
  /// see its cancellations without invalidating the new snapshot or its deltas.
  final class MainDataChain {
    var firstCancelledGeneration: UInt64?
  }

  /// Identifies the share-limit tuple observed for a torrent during updates.
  struct ShareLimitKey: Hashable {
    let ratioLimit: Double
    let seedingTimeLimit: Int
    let inactiveSeedingTimeLimit: Int
    let shareLimitAction: String?

    static func from(_ snapshot: QBittorrentTorrentSnapshot) -> Self {
      Self(
        ratioLimit: snapshot.ratioLimit,
        seedingTimeLimit: snapshot.seedingTimeLimit,
        inactiveSeedingTimeLimit: snapshot.inactiveSeedingTimeLimit,
        shareLimitAction: snapshot.shareLimitAction
      )
    }
  }

  /// Tracks an in-flight share-limit mutation and any concurrent observation.
  struct PendingShareLimitUpdate {
    let id: UUID
    var observed: ShareLimitKey?
  }

  /// Owns `sync/maindata` and inspector caches with single eviction and reset entrypoints.
  struct MainDataCacheStore {
    var lastRid = 0
    var hasCompletedFullSync = false
    var syncGeneration: UInt64 = 0
    var syncChain = MainDataChain()
    var undeliveredRemovals: [String: UInt64] = [:]
    var cacheResetGeneration: UInt64 = 0

    var torrentsByHash: [String: QBittorrentTorrentSnapshot] = [:]
    var pausedTorrentCount = 0
    var categoriesByName: [String: TorrentCategory] = [:]

    var hasReportedShareLimitAction = false
    var pendingShareLimits: [String: PendingShareLimitUpdate] = [:]

    var serverState = QBittorrentServerState()
    var hasServerState = false
    var freeSpaceSavePath: String?
    var savePathGeneration: UInt64 = 0
    var freeSpaceRevision: UInt64 = 0

    var trackersByHash: [String: CachedTrackersEntry] = [:]
    var inferredPrivateByHash: [String: Bool] = [:]
    var fileIndicesByHash: [String: [Int]] = [:]
    var pendingFileIndexScans: [UUID: Set<String>] = [:]
    var trackerErrorProbeLastAttempt: [String: Date] = [:]
    var propertiesByHash: [String: QBittorrentTorrentProperties] = [:]

    mutating func clearTorrents() {
      torrentsByHash.removeAll()
      pausedTorrentCount = 0
    }

    mutating func replaceTorrents(
      _ nextTorrents: [String: QBittorrentTorrentSnapshot],
      pausedCount: Int
    ) {
      torrentsByHash = nextTorrents
      pausedTorrentCount = pausedCount
    }

    mutating func upsertTorrent(_ snapshot: QBittorrentTorrentSnapshot) {
      let previousStopped = torrentsByHash[snapshot.hash]?.isStoppedStatus
      torrentsByHash[snapshot.hash] = snapshot
      let nextStopped = snapshot.isStoppedStatus
      switch (previousStopped, nextStopped) {
      case (nil, true), (false?, true):
        pausedTorrentCount += 1
      case (true?, false):
        pausedTorrentCount = max(0, pausedTorrentCount - 1)
      default:
        break
      }
    }

    @discardableResult
    mutating func removeTorrent(forHash hash: String) -> QBittorrentTorrentSnapshot? {
      guard let removed = torrentsByHash.removeValue(forKey: hash) else {
        return nil
      }
      if removed.isStoppedStatus {
        pausedTorrentCount = max(0, pausedTorrentCount - 1)
      }
      return removed
    }

    mutating func evictFileIndices(for hash: String) {
      fileIndicesByHash.removeValue(forKey: hash)
      for scanID in pendingFileIndexScans.keys {
        pendingFileIndexScans[scanID]?.remove(hash)
      }
    }

    /// Evicts all cached state associated with a single torrent infohash.
    mutating func evict(hash: String) {
      pendingShareLimits.removeValue(forKey: hash)
      removeTorrent(forHash: hash)
      trackersByHash.removeValue(forKey: hash)
      inferredPrivateByHash.removeValue(forKey: hash)
      evictFileIndices(for: hash)
      trackerErrorProbeLastAttempt.removeValue(forKey: hash)
      propertiesByHash.removeValue(forKey: hash)
    }

    /// Prunes pending scans and cached metadata for hashes absent from a full sync.
    mutating func pruneAbsentHashes(retaining presentHashes: Set<String>) {
      for scanID in pendingFileIndexScans.keys {
        pendingFileIndexScans[scanID]?.formIntersection(presentHashes)
      }
      for key in Array(trackersByHash.keys) where !presentHashes.contains(key) {
        trackersByHash.removeValue(forKey: key)
      }
      for key in Array(inferredPrivateByHash.keys) where !presentHashes.contains(key) {
        inferredPrivateByHash.removeValue(forKey: key)
      }
      for key in Array(fileIndicesByHash.keys) where !presentHashes.contains(key) {
        fileIndicesByHash.removeValue(forKey: key)
      }
      for key in Array(trackerErrorProbeLastAttempt.keys) where !presentHashes.contains(key) {
        trackerErrorProbeLastAttempt.removeValue(forKey: key)
      }
      for key in Array(propertiesByHash.keys) where !presentHashes.contains(key) {
        propertiesByHash.removeValue(forKey: key)
      }
    }

    mutating func invalidateFreeSpaceCache() {
      freeSpaceSavePath = nil
      serverState.freeSpaceOnDisk = -1
      savePathGeneration &+= 1
      freeSpaceRevision &+= 1
    }

    /// Clears all sync and inspector caches and advances sync and reset generations.
    mutating func reset() {
      lastRid = 0
      hasCompletedFullSync = false
      syncGeneration &+= 1
      syncChain = MainDataChain()
      undeliveredRemovals.removeAll()
      cacheResetGeneration &+= 1
      clearTorrents()
      categoriesByName.removeAll()
      pendingShareLimits.removeAll()
      hasReportedShareLimitAction = false
      serverState = QBittorrentServerState()
      hasServerState = false
      freeSpaceSavePath = nil
      savePathGeneration &+= 1
      freeSpaceRevision &+= 1
      trackersByHash.removeAll()
      inferredPrivateByHash.removeAll()
      fileIndicesByHash.removeAll()
      pendingFileIndexScans.removeAll()
      trackerErrorProbeLastAttempt.removeAll()
      propertiesByHash.removeAll()
    }
  }
}
