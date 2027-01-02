import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Errors raised by batch operation log persistence.
public enum BatchOperationLogError: LocalizedError, Equatable, Sendable {
  /// Persisting the operation archive failed locally.
  case writeFailed(String)
  /// Requested record identifier does not exist in the store.
  case recordNotFound

  /// Localized, redacted error description.
  public var errorDescription: String? {
    switch self {
    case .writeFailed(let detail):
      return L10n.format(
        "Could not persist operation history: %@",
        SensitiveTextRedactor.redactSensitiveText(detail)
      )
    case .recordNotFound:
      return L10n.string("Operation history record not found.")
    }
  }
}

/// Partial update applied to an existing `BatchOperationItem`.
public struct BatchOperationItemUpdate: Equatable, Sendable {
  /// New outcome status for the item.
  public var status: BatchOutcomeStatus
  /// Updated allowlisted failure or uncertainty category.
  public var failureCategory: BatchFailureCategory?
  /// Whether to overwrite `failureCategory` even when `nil`.
  public var replaceFailureCategory: Bool
  /// Optional resolved torrent ID returned by an import operation.
  public var resolvedTorrentID: TorrentID?
  /// Optional reconciliation timestamp.
  public var reconciledAt: Date?
  /// Optional flag marking a verified label undo complete.
  public var isUndone: Bool?
  /// Optional timestamp when a verified label undo completed.
  public var undoneAt: Date?

  /// Creates an item status update payload.
  public init(
    status: BatchOutcomeStatus,
    failureCategory: BatchFailureCategory? = nil,
    replaceFailureCategory: Bool = true,
    resolvedTorrentID: TorrentID? = nil,
    reconciledAt: Date? = nil,
    isUndone: Bool? = nil,
    undoneAt: Date? = nil
  ) {
    self.status = status
    self.failureCategory = failureCategory
    self.replaceFailureCategory = replaceFailureCategory
    self.resolvedTorrentID = resolvedTorrentID
    self.reconciledAt = reconciledAt
    self.isUndone = isUndone
    self.undoneAt = undoneAt
  }

  /// Applies this update to `item` at `timestamp`.
  public func apply(to item: inout BatchOperationItem, at timestamp: Date) {
    item.status = status
    if replaceFailureCategory {
      item.failureCategory = failureCategory
    } else if let failureCategory {
      item.failureCategory = failureCategory
    }
    if let resolvedTorrentID {
      item.resolveImportedTorrentID(resolvedTorrentID)
    }
    if let reconciledAt {
      item.reconciledAt = reconciledAt
    }
    if let isUndone {
      item.isUndone = isUndone
    }
    if let undoneAt {
      item.undoneAt = undoneAt
    }
    item.updatedAt = timestamp
  }
}

/// Write-ahead persistence interface for bounded redacted batch operation records.
public protocol BatchOperationLogStoring: Sendable {
  /// Non-nil when the existing archive on disk was unreadable or failed validation on load.
  var loadError: String? { get }
  /// Returns all retained records ordered newest-first.
  func loadAll() -> [BatchOperationRecord]
  /// Returns the persisted retention policy.
  func loadRetentionPolicy() -> BatchHistoryRetentionPolicy
  /// Updates and persists the retention policy, pruning records that exceed the new bounds.
  func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws
  /// Persists write-ahead intent *before* a batch dispatches any server mutations.
  func recordIntent(_ record: BatchOperationRecord, now: Date) throws
  /// Updates one or more items within an existing record.
  func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws
  /// Replaces an existing record in the store (for example, after reconciliation).
  func replaceRecord(_ record: BatchOperationRecord, now: Date) throws
  /// Transitions any leftover `requested` items from a prior session to `unknown` (`interrupted`).
  @discardableResult
  func markRestartPendingAsUnknown(now: Date) throws -> Int
  /// Removes all retained operation history records.
  func clearAll() throws
  /// Removes retained records created strictly before `cutoff`.
  func clear(olderThan cutoff: Date) throws
  /// Prunes records exceeding the current retention bounds.
  func pruneExpired(now: Date) throws
}

extension BatchOperationLogStoring {
  /// Default implementation reporting no initial load error for in-memory or custom stores.
  public var loadError: String? { nil }
}

/// Thread-safe in-memory batch operation log store for unit tests and previews.
public final class InMemoryBatchOperationLogStore: BatchOperationLogStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var archive: BatchHistoryArchive
  private var failAllWrites = false
  private var remainingWriteFailures = 0

  /// Creates an in-memory batch operation log store.
  public init(
    records: [BatchOperationRecord] = [],
    retention: BatchHistoryRetentionPolicy = .default
  ) {
    self.archive = BatchHistoryArchive(retention: retention, records: records)
  }

  /// Configures whether every subsequent write fails (used by tests).
  public func setFailAllWrites(_ shouldFail: Bool) {
    lock.withLock {
      failAllWrites = shouldFail
    }
  }

  /// Configures the next `count` write calls to fail (used by tests).
  public func failNextWrites(_ count: Int) {
    lock.withLock {
      remainingWriteFailures = max(0, count)
    }
  }

  /// Returns all retained records ordered newest-first.
  public func loadAll() -> [BatchOperationRecord] {
    lock.withLock { archive.records }
  }

  /// Returns the current retention policy.
  public func loadRetentionPolicy() -> BatchHistoryRetentionPolicy {
    lock.withLock { archive.retention }
  }

  /// Updates the retention policy and prunes records.
  public func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      archive.retention = policy.clamped
      archive.prune(now: now)
    }
  }

  /// Records write-ahead intent in memory.
  public func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      archive.records.removeAll { $0.id == record.id }
      archive.records.insert(record, at: 0)
      archive.prune(now: now)
    }
  }

  /// Updates item statuses inside an existing record.
  public func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == recordID }) else {
        throw BatchOperationLogError.recordNotFound
      }
      var record = archive.records[recordIndex]
      for index in record.items.indices {
        if let update = updates[record.items[index].id] {
          update.apply(to: &record.items[index], at: now)
        }
      }
      record.updatedAt = now
      archive.records[recordIndex] = record
      archive.prune(now: now)
    }
  }

  /// Replaces an existing record by ID.
  public func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == record.id }) else {
        throw BatchOperationLogError.recordNotFound
      }
      archive.records[recordIndex] = record
      archive.prune(now: now)
    }
  }

  /// Marks any leftover `requested` items as `unknown` with `.interrupted`.
  @discardableResult
  public func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try lock.withLock {
      let updatedCount = BatchOperationLogMutation.transitionPendingToUnknown(
        in: &archive.records,
        now: now
      )
      guard updatedCount > 0 else { return 0 }
      try checkWriteFailureLocked()
      return updatedCount
    }
  }

  /// Removes all records.
  public func clearAll() throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      archive.records.removeAll()
    }
  }

  /// Removes records created strictly before `cutoff`.
  public func clear(olderThan cutoff: Date) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      archive.records.removeAll { $0.createdAt < cutoff }
    }
  }

  /// Prunes records exceeding retention bounds.
  public func pruneExpired(now: Date) throws {
    try lock.withLock {
      try checkWriteFailureLocked()
      archive.prune(now: now)
    }
  }

  private func checkWriteFailureLocked() throws {
    if failAllWrites {
      throw BatchOperationLogError.writeFailed("Simulated write failure")
    }
    if remainingWriteFailures > 0 {
      remainingWriteFailures -= 1
      throw BatchOperationLogError.writeFailed("Simulated write failure")
    }
  }
}

/// Atomic file-backed batch operation log store using a snapshot and append-only delta WAL.
public final class FileBatchOperationLogStore: BatchOperationLogStoring, @unchecked Sendable {
  /// Default uncompacted delta count that triggers background compaction.
  public static let defaultCompactionDeltaCountThreshold = 256
  /// Default uncompacted delta byte size that triggers background compaction.
  public static let defaultCompactionDeltaBytesThreshold: Int64 = 8 * 1024 * 1024

  /// Cumulative serialization and compaction metrics recorded by the store.
  public struct PersistenceMetrics: Equatable, Sendable {
    /// Total JSON bytes encoded and appended to the delta WAL.
    public let encodedDeltaBytes: Int64
    /// Total JSON bytes encoded and written to the base snapshot archive.
    public let encodedSnapshotBytes: Int64
    /// Total JSON bytes encoded across both delta WAL and snapshot writes.
    public var totalEncodedBytes: Int64 {
      encodedDeltaBytes + encodedSnapshotBytes
    }
    /// Number of durable delta WAL append operations performed.
    public let deltaWriteCount: Int
    /// Number of atomic snapshot archive writes performed.
    public let snapshotWriteCount: Int
    /// Number of completed snapshot compactions.
    public let compactionCount: Int
    /// Number of delta entries currently pending compaction.
    public let uncompactedDeltaCount: Int
    /// Byte size of the delta WAL currently pending compaction.
    public let uncompactedDeltaBytes: Int64
    /// True if any compaction executed on the main thread.
    public let compactionExecutedOnMainThread: Bool
  }

  private static let maxCachedIndexMaps = 4

  private let fileURL: URL
  private let deltaURL: URL
  private let compactionDeltaCountThreshold: Int
  private let compactionDeltaBytesThreshold: Int64
  private let compactionQueue = DispatchQueue(
    label: "com.purept.batch-log-compaction",
    qos: .utility
  )
  private let compactionGroup = DispatchGroup()
  private let lock = NSLock()
  private var archive: BatchHistoryArchive
  private var unreadableLoadError: String?
  private var snapshotLoadFailed = false
  private var deltaLoadFailed = false

  private var currentDeltaSequence: UInt64
  private var lastCompactedSequence: UInt64
  private var currentDeltaFileSize: Int64
  private var uncompactedDeltaCount: Int
  private var uncompactedDeltaBytes: Int64
  private var deltasAppendedSinceCompactionStart = 0
  private var storeEpoch: UInt64 = 0
  private var isCompacting = false
  private var needsStaleDeltaCleanup = false
  private var deltaNeedsTrailingNewline = false

  private var encodedDeltaBytes: Int64 = 0
  private var encodedSnapshotBytes: Int64 = 0
  private var deltaWriteCount = 0
  private var snapshotWriteCount = 0
  private var compactionCount = 0
  private var compactionExecutedOnMainThread = false

  private var itemIndexCache: [UUID: [UUID: Int]] = [:]
  private var itemIndexOrder: [UUID] = []

  #if canImport(Darwin)
    private var deltaFileDescriptor: Int32 = -1
  #endif

  /// Internal test hook invoked after encoding a snapshot and before committing the swap.
  var beforeCompactionCommitForTesting: (@Sendable () -> Void)?
  /// Internal test hook invoked before writing the replacement snapshot in `clearAll()`.
  var beforeClearSnapshotWriteForTesting: (@Sendable () throws -> Void)?
  /// Internal test hook invoked after committing the empty snapshot and before removing deltas.
  var beforeClearDeltaRemovalForTesting: (@Sendable () throws -> Void)?

  /// Creates a file-backed store rooted at `fileURL`.
  public init(
    fileURL: URL = FileBatchOperationLogStore.defaultFileURL(),
    compactionDeltaCountThreshold: Int = FileBatchOperationLogStore
      .defaultCompactionDeltaCountThreshold,
    compactionDeltaBytesThreshold: Int64 = FileBatchOperationLogStore
      .defaultCompactionDeltaBytesThreshold
  ) {
    self.fileURL = fileURL
    self.deltaURL = Self.deltaFileURL(for: fileURL)
    self.compactionDeltaCountThreshold = max(1, compactionDeltaCountThreshold)
    self.compactionDeltaBytesThreshold = max(1, compactionDeltaBytesThreshold)
    let loadResult = Self.loadArchive(from: fileURL, deltaURL: self.deltaURL)
    self.archive = loadResult.archive
    self.unreadableLoadError = loadResult.error
    self.snapshotLoadFailed = loadResult.snapshotFailed
    self.deltaLoadFailed = loadResult.deltaFailed
    self.currentDeltaSequence = loadResult.currentSequence
    self.lastCompactedSequence = loadResult.baseSequence
    self.currentDeltaFileSize = loadResult.deltaFileSize
    self.uncompactedDeltaCount = loadResult.deltaEntryCount
    self.uncompactedDeltaBytes = loadResult.deltaFileSize
    self.deltaNeedsTrailingNewline = loadResult.needsTrailingNewline
    self.needsStaleDeltaCleanup =
      loadResult.error == nil
      && loadResult.baseSequence == loadResult.currentSequence
      && loadResult.deltaEntryCount > 0
  }

  deinit {
    #if canImport(Darwin)
      if deltaFileDescriptor >= 0 {
        Darwin.close(deltaFileDescriptor)
        deltaFileDescriptor = -1
      }
    #endif
  }

  /// Non-nil when an existing archive or delta file could not be read safely on startup.
  public var loadError: String? {
    lock.withLock { unreadableLoadError }
  }

  /// URL of the append-only NDJSON delta journal sidecar paired with this store.
  public var deltaFileURL: URL {
    deltaURL
  }

  /// Current cumulative serialization and compaction metrics for this store instance.
  public var persistenceMetrics: PersistenceMetrics {
    lock.withLock {
      PersistenceMetrics(
        encodedDeltaBytes: encodedDeltaBytes,
        encodedSnapshotBytes: encodedSnapshotBytes,
        deltaWriteCount: deltaWriteCount,
        snapshotWriteCount: snapshotWriteCount,
        compactionCount: compactionCount,
        uncompactedDeltaCount: uncompactedDeltaCount,
        uncompactedDeltaBytes: uncompactedDeltaBytes,
        compactionExecutedOnMainThread: compactionExecutedOnMainThread
      )
    }
  }

  /// Returns the default Application Support URL for storing the batch operation history log.
  public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("batch-operation-log-v1.json", isDirectory: false)
  }

  /// Returns the delta WAL sidecar URL corresponding to a snapshot archive URL.
  public static func deltaFileURL(for fileURL: URL) -> URL {
    fileURL.deletingLastPathComponent()
      .appendingPathComponent("\(fileURL.lastPathComponent).deltas.ndjson", isDirectory: false)
  }

  /// Returns all retained records ordered newest-first.
  public func loadAll() -> [BatchOperationRecord] {
    lock.withLock { archive.records }
  }

  /// Returns the persisted retention policy.
  public func loadRetentionPolicy() -> BatchHistoryRetentionPolicy {
    lock.withLock { archive.retention }
  }

  /// Updates the retention policy, prunes records, and appends a durable delta entry.
  public func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      let clamped = policy.clamped
      var candidate = archive
      candidate.retention = clamped
      let beforeIDs = archive.records.map(\.id)
      candidate.prune(now: now)
      let removedIDs = BatchOperationLogMutation.removedIDs(
        before: beforeIDs,
        after: candidate.records
      )
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .updateRetentionPolicy,
        now: now,
        retention: clamped,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      let previousIDSet = Set(beforeIDs)
      archive = candidate
      pruneItemIndexCacheLocked(previousIDs: previousIDSet)
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Persists write-ahead intent synchronously before any server request is dispatched.
  public func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      let previousIDSet = Set(archive.records.map(\.id))
      var candidateRecords = archive.records
      candidateRecords.removeAll { $0.id == record.id }
      candidateRecords.insert(record, at: 0)
      let candidateBeforePruneIDs = candidateRecords.map(\.id)
      var candidate = BatchHistoryArchive(
        schemaVersion: archive.schemaVersion,
        retention: archive.retention,
        records: candidateRecords,
        appliedDeltaSequence: archive.appliedDeltaSequence
      )
      candidate.prune(now: now)
      let removedIDs = BatchOperationLogMutation.removedIDs(
        before: candidateBeforePruneIDs,
        after: candidate.records
      )
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .recordIntent,
        now: now,
        record: record,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      archive = candidate
      invalidateItemIndexLocked(for: record.id)
      pruneItemIndexCacheLocked(previousIDs: previousIDSet)
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Updates one or more item statuses by appending a compact durable delta entry.
  public func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == recordID }) else {
        throw BatchOperationLogError.recordNotFound
      }
      let recordCreatedAt = archive.records[recordIndex].createdAt
      let needsPrune = BatchOperationLogMutation.needsPruneAfterItemUpdate(
        records: archive.records,
        recordIndex: recordIndex,
        recordCreatedAt: recordCreatedAt,
        retention: archive.retention,
        now: now
      )
      let removedIDs: [UUID]?
      if needsPrune {
        let policy = archive.retention.clamped
        let cutoff = now.addingTimeInterval(-TimeInterval(policy.maxAgeDays) * 86_400)
        var surviving = archive.records
        surviving[recordIndex].updatedAt = now
        let beforeIDs = surviving.map(\.id)
        surviving = BatchOperationLogMutation.sortNewestFirst(
          surviving.filter { $0.createdAt >= cutoff }
        )
        if surviving.count > policy.maxRecords {
          surviving = Array(surviving.prefix(policy.maxRecords))
        }
        removedIDs = BatchOperationLogMutation.removedIDs(before: beforeIDs, after: surviving)
      } else {
        removedIDs = nil
      }
      let compactUpdates = updates.map {
        BatchOperationDeltaItemUpdate(id: $0.key, update: $0.value)
      }
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .updateItemStatuses,
        now: now,
        recordID: recordID,
        updates: compactUpdates,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      applyItemUpdatesInPlaceLocked(
        recordIndex: recordIndex,
        updates: updates,
        now: now,
        needsPrune: needsPrune,
        removedRecordIDs: removedIDs
      )
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Replaces an existing record by appending a durable delta entry for that record only.
  public func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == record.id }) else {
        throw BatchOperationLogError.recordNotFound
      }
      let beforeIDs = archive.records.map(\.id)
      var candidate = archive
      candidate.records[recordIndex] = record
      candidate.prune(now: now)
      let removedIDs = BatchOperationLogMutation.removedIDs(
        before: beforeIDs,
        after: candidate.records
      )
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .replaceRecord,
        now: now,
        record: record,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      let previousIDSet = Set(beforeIDs)
      archive = candidate
      invalidateItemIndexLocked(for: record.id)
      pruneItemIndexCacheLocked(previousIDs: previousIDSet)
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Converts any leftover `requested` items from a prior session to `unknown` (`interrupted`).
  @discardableResult
  public func markRestartPendingAsUnknown(now: Date) throws -> Int {
    let result = try lock.withLock { () -> (count: Int, shouldCompact: Bool) in
      try ensureReadableLocked()
      let hasPending = archive.records.contains { record in
        record.items.contains { $0.status == .requested }
      }
      guard hasPending else { return (0, false) }
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .markRestartPendingAsUnknown,
        now: now
      )
      try appendDeltaLocked(entry)
      let updatedCount = BatchOperationLogMutation.transitionPendingToUnknown(
        in: &archive.records,
        now: now
      )
      return (updatedCount, shouldScheduleCompactionLocked())
    }
    if result.shouldCompact {
      dispatchBackgroundCompaction()
    }
    return result.count
  }

  /// Clears all retained operation history records, backing up corrupt files first.
  public func clearAll() throws {
    try lock.withLock {
      let fileManager = FileManager.default
      let deltaExisted = fileManager.fileExists(atPath: deltaURL.path)
      if unreadableLoadError != nil {
        if snapshotLoadFailed {
          try Self.backupCorruptFile(at: fileURL, prefix: "batch-operation-log-corrupt")
        }
        if deltaLoadFailed || (snapshotLoadFailed && deltaExisted) {
          try Self.backupCorruptFile(at: deltaURL, prefix: "batch-operation-log-deltas-corrupt")
        }
        if !snapshotLoadFailed && !deltaLoadFailed {
          try Self.backupCorruptFile(at: fileURL, prefix: "batch-operation-log-corrupt")
        }
        // Without a trusted watermark, remove the delta sidecar before replacing the snapshot
        // so any unlink failure stays fail-closed without mutating the snapshot or memory.
        closeDeltaHandleLocked()
        if let beforeClearDeltaRemovalForTesting {
          try beforeClearDeltaRemovalForTesting()
        }
        let removedDelta = try Self.removeFileIfPresent(at: deltaURL)
        if removedDelta {
          try? Self.fsyncParentDirectory(of: deltaURL)
        }
        if let beforeClearSnapshotWriteForTesting {
          try beforeClearSnapshotWriteForTesting()
        }
        let candidate = BatchHistoryArchive(
          retention: archive.retention,
          records: [],
          appliedDeltaSequence: currentDeltaSequence
        )
        let writtenBytes = try Self.writeArchive(candidate, to: fileURL)
        storeEpoch &+= 1
        encodedSnapshotBytes += writtenBytes
        snapshotWriteCount += 1
        archive = candidate
        lastCompactedSequence = currentDeltaSequence
        currentDeltaFileSize = 0
        uncompactedDeltaCount = 0
        uncompactedDeltaBytes = 0
        deltasAppendedSinceCompactionStart = 0
        needsStaleDeltaCleanup = false
        deltaNeedsTrailingNewline = false
        invalidateAllItemIndicesLocked()
        unreadableLoadError = nil
        snapshotLoadFailed = false
        deltaLoadFailed = false
        return
      }
      // On a healthy store, commit the empty snapshot with the applied sequence watermark before
      // retiring the delta sidecar so a failed snapshot write preserves the full history.
      if let beforeClearSnapshotWriteForTesting {
        try beforeClearSnapshotWriteForTesting()
      }
      let candidate = BatchHistoryArchive(
        retention: archive.retention,
        records: [],
        appliedDeltaSequence: currentDeltaSequence
      )
      let writtenBytes = try Self.writeArchive(candidate, to: fileURL)
      storeEpoch &+= 1
      encodedSnapshotBytes += writtenBytes
      snapshotWriteCount += 1
      archive = candidate
      lastCompactedSequence = currentDeltaSequence
      invalidateAllItemIndicesLocked()

      closeDeltaHandleLocked()
      do {
        if let beforeClearDeltaRemovalForTesting {
          try beforeClearDeltaRemovalForTesting()
        }
        let removedDelta = try Self.removeFileIfPresent(at: deltaURL)
        if removedDelta {
          try? Self.fsyncParentDirectory(of: deltaURL)
        }
        currentDeltaFileSize = 0
        uncompactedDeltaCount = 0
        uncompactedDeltaBytes = 0
        deltasAppendedSinceCompactionStart = 0
        needsStaleDeltaCleanup = false
        deltaNeedsTrailingNewline = false
      } catch {
        // Snapshot already records appliedDeltaSequence; mark stale delta cleanup for retry.
        needsStaleDeltaCleanup = true
      }
    }
  }

  /// Clears retained records created strictly before `cutoff` via a durable delta entry.
  public func clear(olderThan cutoff: Date) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      let removedIDs = archive.records.filter { $0.createdAt < cutoff }.map(\.id)
      guard !removedIDs.isEmpty else { return false }
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .clearOlderThan,
        now: cutoff,
        cutoff: cutoff,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      let beforeIDs = Set(archive.records.map(\.id))
      let removedSet = Set(removedIDs)
      archive.records.removeAll { removedSet.contains($0.id) }
      pruneItemIndexCacheLocked(previousIDs: beforeIDs)
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Prunes records exceeding retention bounds and records a delta if anything changed.
  public func pruneExpired(now: Date) throws {
    let shouldCompact = try lock.withLock { () -> Bool in
      try ensureReadableLocked()
      let beforeIDs = archive.records.map(\.id)
      var candidate = archive
      candidate.prune(now: now)
      let removedIDs = BatchOperationLogMutation.removedIDs(
        before: beforeIDs,
        after: candidate.records
      )
      guard !removedIDs.isEmpty else { return false }
      let seq = nextDeltaSequenceLocked()
      let entry = BatchOperationDeltaEntry(
        sequence: seq,
        kind: .pruneExpired,
        now: now,
        removedRecordIDs: removedIDs
      )
      try appendDeltaLocked(entry)
      let previousIDSet = Set(beforeIDs)
      archive = candidate
      pruneItemIndexCacheLocked(previousIDs: previousIDSet)
      return shouldScheduleCompactionLocked()
    }
    if shouldCompact {
      dispatchBackgroundCompaction()
    }
  }

  /// Synchronously compacts pending delta entries into the base snapshot archive off main thread.
  @discardableResult
  public func compactNow() throws -> Bool {
    final class ResultBox: @unchecked Sendable {
      var result: Result<Bool, any Error> = .success(false)
    }
    let box = ResultBox()
    let semaphore = DispatchSemaphore(value: 0)
    let group = compactionGroup
    group.enter()
    compactionQueue.async {
      defer {
        group.leave()
        semaphore.signal()
      }
      do {
        box.result = .success(try self.performCompaction(force: true))
      } catch {
        box.result = .failure(error)
      }
    }
    semaphore.wait()
    return try box.result.get()
  }

  /// Waits for any queued background compaction work to finish without running it on the caller.
  public func waitForPendingCompaction() {
    compactionGroup.wait()
  }

  private func dispatchBackgroundCompaction() {
    let group = compactionGroup
    group.enter()
    compactionQueue.async { [weak self] in
      defer { group.leave() }
      guard let self else { return }
      // Background compaction errors leave the durable delta WAL untouched for retry.
      _ = try? self.performCompaction(force: false)
    }
  }

  private func performCompaction(force: Bool) throws -> Bool {
    struct CompactionPlan {
      let snapshot: BatchHistoryArchive
      let snapshotSequence: UInt64
      let epoch: UInt64
      let compactingOffset: Int64
    }

    let plan = try lock.withLock { () -> CompactionPlan? in
      compactionExecutedOnMainThread = compactionExecutedOnMainThread || Thread.isMainThread
      guard unreadableLoadError == nil, !isCompacting, uncompactedDeltaCount > 0 else {
        return nil
      }
      if !force && !shouldScheduleCompactionLocked() {
        return nil
      }
      // Terminate an unterminated final record before capturing compactingOffset so concurrent
      // appends never start with a leading LF inside the trailing slice.
      try ensureTrailingNewlineLocked()
      var snapshot = archive
      snapshot.appliedDeltaSequence = currentDeltaSequence
      let capturedPlan = CompactionPlan(
        snapshot: snapshot,
        snapshotSequence: currentDeltaSequence,
        epoch: storeEpoch,
        compactingOffset: currentDeltaFileSize
      )
      isCompacting = true
      deltasAppendedSinceCompactionStart = 0
      return capturedPlan
    }

    guard let plan else { return false }

    let tempURL: URL
    let writtenBytes: Int64
    do {
      let prepared = try Self.writeTempSnapshot(plan.snapshot, nextTo: fileURL)
      tempURL = prepared.tempURL
      writtenBytes = prepared.byteCount
    } catch {
      lock.withLock {
        isCompacting = false
        deltasAppendedSinceCompactionStart = 0
      }
      throw error
    }

    if let hook = lock.withLock({ beforeCompactionCommitForTesting }) {
      hook()
    }

    return try lock.withLock { () -> Bool in
      defer {
        isCompacting = false
        deltasAppendedSinceCompactionStart = 0
      }
      guard storeEpoch == plan.epoch, unreadableLoadError == nil else {
        try? FileManager.default.removeItem(at: tempURL)
        return false
      }
      do {
        try Self.replaceFileAtomically(tempURL: tempURL, destinationURL: fileURL)
      } catch {
        try? FileManager.default.removeItem(at: tempURL)
        throw error
      }
      encodedSnapshotBytes += writtenBytes
      snapshotWriteCount += 1
      compactionCount += 1
      lastCompactedSequence = plan.snapshotSequence

      // Snapshot already records appliedDeltaSequence, so trim failures cannot lose data.
      if currentDeltaSequence == plan.snapshotSequence {
        closeDeltaHandleLocked()
        do {
          let removed = try Self.removeFileIfPresent(at: deltaURL)
          if removed {
            try? Self.fsyncParentDirectory(of: deltaURL)
          }
          currentDeltaFileSize = 0
          uncompactedDeltaCount = 0
          uncompactedDeltaBytes = 0
          needsStaleDeltaCleanup = false
          deltaNeedsTrailingNewline = false
        } catch {
          // Keep counters intact when stale delta removal fails so compaction retries cleanly.
          needsStaleDeltaCleanup = true
        }
      } else {
        do {
          let trailing = try Self.readTrailingBytes(
            from: deltaURL,
            startingAt: plan.compactingOffset
          )
          let tempDelta = try Self.writeTempData(
            trailing,
            nextTo: deltaURL,
            prefix: ".batch-operation-log-delta"
          )
          closeDeltaHandleLocked()
          do {
            try Self.replaceFileAtomically(tempURL: tempDelta, destinationURL: deltaURL)
          } catch {
            try? FileManager.default.removeItem(at: tempDelta)
            throw error
          }
          currentDeltaFileSize = Int64(trailing.count)
          uncompactedDeltaCount = deltasAppendedSinceCompactionStart
          uncompactedDeltaBytes = Int64(trailing.count)
          needsStaleDeltaCleanup = false
        } catch {
          // Leave existing delta file intact; replay skips entries <= appliedDeltaSequence.
          needsStaleDeltaCleanup = true
        }
      }
      return true
    }
  }

  private func ensureReadableLocked() throws {
    if let unreadableLoadError {
      throw BatchOperationLogError.writeFailed(unreadableLoadError)
    }
  }

  private func nextDeltaSequenceLocked() -> UInt64 {
    currentDeltaSequence &+ 1
  }

  private func shouldScheduleCompactionLocked() -> Bool {
    guard !isCompacting else { return false }
    return needsStaleDeltaCleanup
      || uncompactedDeltaCount >= compactionDeltaCountThreshold
      || uncompactedDeltaBytes >= compactionDeltaBytesThreshold
  }

  private func appendDeltaLocked(_ entry: BatchOperationDeltaEntry) throws {
    let lineData = try Self.encodeDeltaLine(entry)
    try ensureBaseSnapshotExistsLocked()
    try ensureTrailingNewlineLocked()
    let writtenBytes = try appendLineDataLocked(lineData)
    currentDeltaSequence = entry.sequence
    currentDeltaFileSize += writtenBytes
    uncompactedDeltaCount += 1
    uncompactedDeltaBytes += writtenBytes
    if isCompacting {
      deltasAppendedSinceCompactionStart += 1
    }
    encodedDeltaBytes += writtenBytes
    deltaWriteCount += 1
  }

  private func ensureTrailingNewlineLocked() throws {
    guard deltaNeedsTrailingNewline else { return }
    let writtenBytes = try appendLineDataLocked(Data([0x0A]))
    currentDeltaFileSize += writtenBytes
    uncompactedDeltaBytes += writtenBytes
    deltaNeedsTrailingNewline = false
  }

  private func ensureBaseSnapshotExistsLocked() throws {
    let fileManager = FileManager.default
    guard !fileManager.fileExists(atPath: fileURL.path) else { return }
    let emptySnapshot = BatchHistoryArchive(
      retention: archive.retention,
      records: [],
      appliedDeltaSequence: lastCompactedSequence
    )
    let bytes = try Self.writeArchive(emptySnapshot, to: fileURL)
    encodedSnapshotBytes += bytes
    snapshotWriteCount += 1
  }

  private func appendLineDataLocked(_ data: Data) throws -> Int64 {
    let fileManager = FileManager.default
    let parentURL = deltaURL.deletingLastPathComponent()
    do {
      try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
    } catch {
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }

    #if canImport(Darwin)
      var createdNewFile = false
      if deltaFileDescriptor < 0 {
        let existedBefore = fileManager.fileExists(atPath: deltaURL.path)
        let fd = Darwin.open(deltaURL.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to open operation delta log (errno \(code))."
          )
        }
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        deltaFileDescriptor = fd
        createdNewFile = !existedBefore
      }
      let previousOffset = Darwin.lseek(deltaFileDescriptor, 0, SEEK_END)
      if previousOffset >= 0 {
        currentDeltaFileSize = Int64(previousOffset)
      }
      do {
        try Self.writeAll(data, to: deltaFileDescriptor)
        if Darwin.fsync(deltaFileDescriptor) != 0 {
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to sync operation delta log (errno \(code))."
          )
        }
        if createdNewFile {
          try Self.fsyncParentDirectory(of: deltaURL)
        }
        return Int64(data.count)
      } catch {
        if previousOffset >= 0 {
          _ = Darwin.ftruncate(deltaFileDescriptor, previousOffset)
          _ = Darwin.lseek(deltaFileDescriptor, previousOffset, SEEK_SET)
        }
        closeDeltaHandleLocked()
        throw error
      }
    #else
      do {
        if !fileManager.fileExists(atPath: deltaURL.path) {
          guard fileManager.createFile(atPath: deltaURL.path, contents: nil) else {
            throw BatchOperationLogError.writeFailed("Unable to create operation delta log.")
          }
        }
        let handle = try FileHandle(forWritingTo: deltaURL)
        defer { try? handle.close() }
        let previousOffset = try handle.seekToEnd()
        currentDeltaFileSize = Int64(previousOffset)
        do {
          try handle.write(contentsOf: data)
          try handle.synchronize()
          return Int64(data.count)
        } catch {
          try? handle.truncate(atOffset: previousOffset)
          throw error
        }
      } catch let error as BatchOperationLogError {
        throw error
      } catch {
        throw BatchOperationLogError.writeFailed(error.localizedDescription)
      }
    #endif
  }

  private func closeDeltaHandleLocked() {
    #if canImport(Darwin)
      if deltaFileDescriptor >= 0 {
        Darwin.close(deltaFileDescriptor)
        deltaFileDescriptor = -1
      }
    #endif
  }

  private func applyItemUpdatesInPlaceLocked(
    recordIndex: Int,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date,
    needsPrune: Bool,
    removedRecordIDs: [UUID]?
  ) {
    let recordID = archive.records[recordIndex].id
    if let indexMap = recordItemIndicesLocked(for: recordIndex) {
      for (itemID, update) in updates {
        if let itemIndex = indexMap[itemID] {
          update.apply(to: &archive.records[recordIndex].items[itemIndex], at: now)
        }
      }
    } else {
      for index in archive.records[recordIndex].items.indices {
        let itemID = archive.records[recordIndex].items[index].id
        if let update = updates[itemID] {
          update.apply(to: &archive.records[recordIndex].items[index], at: now)
        }
      }
    }
    archive.records[recordIndex].updatedAt = now

    if needsPrune {
      let beforeIDs = Set(archive.records.map(\.id))
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
      } else {
        archive.prune(now: now)
      }
      pruneItemIndexCacheLocked(previousIDs: beforeIDs)
    } else {
      touchItemIndexCacheLocked(for: recordID)
    }
  }

  private func recordItemIndicesLocked(for recordIndex: Int) -> [UUID: Int]? {
    let recordID = archive.records[recordIndex].id
    let items = archive.records[recordIndex].items
    if let cached = itemIndexCache[recordID], cached.count == items.count {
      touchItemIndexCacheLocked(for: recordID)
      return cached
    }
    var map: [UUID: Int] = [:]
    map.reserveCapacity(items.count)
    for index in items.indices {
      let itemID = items[index].id
      if map.updateValue(index, forKey: itemID) != nil {
        return nil
      }
    }
    itemIndexCache[recordID] = map
    touchItemIndexCacheLocked(for: recordID)
    while itemIndexOrder.count > Self.maxCachedIndexMaps {
      let evicted = itemIndexOrder.removeFirst()
      itemIndexCache.removeValue(forKey: evicted)
    }
    return map
  }

  private func touchItemIndexCacheLocked(for recordID: UUID) {
    guard itemIndexCache[recordID] != nil else { return }
    itemIndexOrder.removeAll { $0 == recordID }
    itemIndexOrder.append(recordID)
  }

  private func invalidateItemIndexLocked(for recordID: UUID) {
    itemIndexCache.removeValue(forKey: recordID)
    itemIndexOrder.removeAll { $0 == recordID }
  }

  private func pruneItemIndexCacheLocked(previousIDs: Set<UUID>) {
    guard !itemIndexCache.isEmpty else { return }
    let survivingIDs = Set(archive.records.map(\.id))
    let removed = previousIDs.subtracting(survivingIDs)
    for id in removed {
      invalidateItemIndexLocked(for: id)
    }
  }

  private func invalidateAllItemIndicesLocked() {
    itemIndexCache.removeAll()
    itemIndexOrder.removeAll()
  }

  private struct LoadResult {
    let archive: BatchHistoryArchive
    let error: String?
    let snapshotFailed: Bool
    let deltaFailed: Bool
    let baseSequence: UInt64
    let currentSequence: UInt64
    let deltaFileSize: Int64
    let deltaEntryCount: Int
    let needsTrailingNewline: Bool
  }

  private static func loadArchive(from fileURL: URL, deltaURL: URL) -> LoadResult {
    let fileManager = FileManager.default
    var archive = BatchHistoryArchive()
    var baseSequence: UInt64 = 0

    if fileManager.fileExists(atPath: fileURL.path) {
      do {
        let data = try Data(contentsOf: fileURL)
        let decoder = makeDecoder()
        archive = try decoder.decode(BatchHistoryArchive.self, from: data)
        baseSequence = archive.appliedDeltaSequence ?? 0
      } catch {
        let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
        return LoadResult(
          archive: BatchHistoryArchive(),
          error: "Existing operation history could not be read: \(detail)",
          snapshotFailed: true,
          deltaFailed: false,
          baseSequence: 0,
          currentSequence: 0,
          deltaFileSize: 0,
          deltaEntryCount: 0,
          needsTrailingNewline: false
        )
      }
    }

    guard fileManager.fileExists(atPath: deltaURL.path) else {
      return LoadResult(
        archive: archive,
        error: nil,
        snapshotFailed: false,
        deltaFailed: false,
        baseSequence: baseSequence,
        currentSequence: baseSequence,
        deltaFileSize: 0,
        deltaEntryCount: 0,
        needsTrailingNewline: false
      )
    }

    do {
      let deltaData = try Data(contentsOf: deltaURL)
      let replay = try replayDeltaData(
        deltaData,
        onto: &archive,
        baseSequence: baseSequence
      )
      return LoadResult(
        archive: archive,
        error: nil,
        snapshotFailed: false,
        deltaFailed: false,
        baseSequence: baseSequence,
        currentSequence: replay.maxSequence,
        deltaFileSize: Int64(deltaData.count),
        deltaEntryCount: replay.entryCount,
        needsTrailingNewline: replay.needsTrailingNewline
      )
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return LoadResult(
        archive: BatchHistoryArchive(),
        error: "Existing operation history deltas could not be read: \(detail)",
        snapshotFailed: false,
        deltaFailed: true,
        baseSequence: 0,
        currentSequence: 0,
        deltaFileSize: 0,
        deltaEntryCount: 0,
        needsTrailingNewline: false
      )
    }
  }

  private static func replayDeltaData(
    _ data: Data,
    onto archive: inout BatchHistoryArchive,
    baseSequence: UInt64
  ) throws -> (maxSequence: UInt64, entryCount: Int, needsTrailingNewline: Bool) {
    guard !data.isEmpty else { return (baseSequence, 0, false) }
    let decoder = makeDecoder()
    var maxSequence = baseSequence
    var maxReplayedSequence = baseSequence
    var entryCount = 0
    var replayIndexCache: [UUID: [UUID: Int]] = [:]

    let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
    for (lineIndex, rawLine) in lines.enumerated() {
      if rawLine.isEmpty {
        if lineIndex == lines.count - 1 {
          continue
        }
        throw BatchOperationLogError.writeFailed("Unexpected blank line in delta log.")
      }
      let entry = try decoder.decode(BatchOperationDeltaEntry.self, from: Data(rawLine))
      entryCount += 1
      if entry.sequence <= baseSequence {
        maxSequence = max(maxSequence, entry.sequence)
        continue
      }
      guard entry.sequence > maxReplayedSequence else {
        throw BatchOperationLogError.writeFailed("Non-monotonic sequence in delta log.")
      }
      maxReplayedSequence = entry.sequence
      maxSequence = max(maxSequence, entry.sequence)
      try entry.apply(to: &archive, indexCache: &replayIndexCache)
    }

    return (maxSequence, entryCount, data.last != 0x0A)
  }

  private static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  private static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  private static func encodeDeltaLine(_ entry: BatchOperationDeltaEntry) throws -> Data {
    do {
      var data = try makeEncoder().encode(entry)
      data.append(0x0A)
      return data
    } catch {
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
  }

  private static func backupCorruptFile(at url: URL, prefix: String) throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: url.path) else { return }
    let stamp = Int(Date().timeIntervalSince1970)
    let ext = url.pathExtension.isEmpty ? "json" : url.pathExtension
    let backupURL = url.deletingLastPathComponent()
      .appendingPathComponent("\(prefix)-\(stamp)-\(UUID().uuidString).\(ext)")
    do {
      try fileManager.copyItem(at: url, to: backupURL)
      #if canImport(Darwin)
        try fileManager.setAttributes(
          [.posixPermissions: NSNumber(value: 0o600)],
          ofItemAtPath: backupURL.path
        )
      #endif
    } catch {
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
  }

  private static func writeArchive(_ archive: BatchHistoryArchive, to fileURL: URL) throws -> Int64
  {
    let prepared = try writeTempSnapshot(archive, nextTo: fileURL)
    do {
      try replaceFileAtomically(tempURL: prepared.tempURL, destinationURL: fileURL)
      return prepared.byteCount
    } catch {
      try? FileManager.default.removeItem(at: prepared.tempURL)
      throw error
    }
  }

  private static func writeTempSnapshot(
    _ archive: BatchHistoryArchive,
    nextTo fileURL: URL
  ) throws -> (tempURL: URL, byteCount: Int64) {
    let data: Data
    do {
      data = try makeEncoder().encode(archive)
    } catch {
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
    let tempURL = try writeTempData(data, nextTo: fileURL, prefix: ".batch-operation-log")
    return (tempURL, Int64(data.count))
  }

  private static func writeTempData(
    _ data: Data,
    nextTo fileURL: URL,
    prefix: String
  ) throws -> URL {
    let fileManager = FileManager.default
    let parentURL = fileURL.deletingLastPathComponent()
    let tempURL = parentURL.appendingPathComponent("\(prefix)-\(UUID().uuidString).tmp")
    do {
      try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
      #if canImport(Darwin)
        let fd = Darwin.open(
          tempURL.path,
          O_WRONLY | O_CREAT | O_EXCL,
          S_IRUSR | S_IWUSR
        )
        guard fd >= 0 else {
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to create temporary history file (errno \(code))."
          )
        }
        defer { Darwin.close(fd) }
        try writeAll(data, to: fd)
        if Darwin.fsync(fd) != 0 {
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to sync temporary history file (errno \(code))."
          )
        }
      #else
        guard fileManager.createFile(atPath: tempURL.path, contents: data) else {
          throw BatchOperationLogError.writeFailed("Unable to create temporary history file.")
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }
        try handle.synchronize()
      #endif
      return tempURL
    } catch let error as BatchOperationLogError {
      try? fileManager.removeItem(at: tempURL)
      throw error
    } catch {
      try? fileManager.removeItem(at: tempURL)
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
  }

  private static func replaceFileAtomically(tempURL: URL, destinationURL: URL) throws {
    #if canImport(Darwin)
      if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
        let code = errno
        throw BatchOperationLogError.writeFailed(
          "Unable to atomically replace history file (errno \(code))."
        )
      }
      try? fsyncParentDirectory(of: destinationURL)
    #else
      let fileManager = FileManager.default
      if fileManager.fileExists(atPath: destinationURL.path) {
        _ = try fileManager.replaceItemAt(destinationURL, withItemAt: tempURL)
      } else {
        try fileManager.moveItem(at: tempURL, to: destinationURL)
      }
    #endif
  }

  private static func removeFileIfPresent(at url: URL) throws -> Bool {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: url.path) else {
      return false
    }
    do {
      try fileManager.removeItem(at: url)
      return true
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
    {
      return false
    } catch {
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
  }

  private static func fsyncParentDirectory(of url: URL) throws {
    #if canImport(Darwin)
      let dirPath = url.deletingLastPathComponent().path
      let dirFD = Darwin.open(dirPath, O_RDONLY)
      guard dirFD >= 0 else {
        let code = errno
        if code == EINVAL || code == ENOTSUP {
          return
        }
        throw BatchOperationLogError.writeFailed(
          "Unable to open operation history directory for sync (errno \(code))."
        )
      }
      defer { Darwin.close(dirFD) }
      if Darwin.fsync(dirFD) != 0 {
        let code = errno
        if code == EINVAL || code == ENOTSUP || code == EBADF || code == EROFS {
          return
        }
        throw BatchOperationLogError.writeFailed(
          "Unable to sync operation history directory (errno \(code))."
        )
      }
    #endif
  }

  private static func readTrailingBytes(from fileURL: URL, startingAt offset: Int64) throws -> Data
  {
    guard offset >= 0 else {
      throw BatchOperationLogError.writeFailed("Invalid delta compaction offset.")
    }
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    let fileSize = Int64(try handle.seekToEnd())
    guard fileSize >= offset else {
      throw BatchOperationLogError.writeFailed("Delta log shrank unexpectedly during compaction.")
    }
    let length = fileSize - offset
    guard length > 0 else { return Data() }
    try handle.seek(toOffset: UInt64(offset))
    return try handle.readToEnd() ?? Data()
  }

  #if canImport(Darwin)
    private static func writeAll(_ data: Data, to fd: Int32) throws {
      try data.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var totalWritten = 0
        while totalWritten < rawBuffer.count {
          let remaining = rawBuffer.count - totalWritten
          let written = Darwin.write(fd, baseAddress.advanced(by: totalWritten), remaining)
          if written > 0 {
            totalWritten += written
            continue
          }
          if written == -1 && errno == EINTR {
            continue
          }
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to write operation history file (errno \(code))."
          )
        }
      }
    }
  #endif
}

private enum BatchOperationDeltaKind: String, Codable, Sendable {
  case recordIntent = "i"
  case updateItemStatuses = "u"
  case replaceRecord = "r"
  case markRestartPendingAsUnknown = "p"
  case updateRetentionPolicy = "t"
  case clearOlderThan = "c"
  case pruneExpired = "x"
}

private struct BatchOperationDeltaItemUpdate: Codable, Sendable {
  let id: UUID
  let status: BatchOutcomeStatus
  let failureCategory: BatchFailureCategory?
  let replaceFailureCategory: Bool?
  let resolvedTorrentID: TorrentID?
  let reconciledAt: Date?
  let isUndone: Bool?
  let undoneAt: Date?

  private enum CodingKeys: String, CodingKey {
    case id = "i"
    case status = "s"
    case failureCategory = "f"
    case replaceFailureCategory = "rf"
    case resolvedTorrentID = "tid"
    case reconciledAt = "ra"
    case isUndone = "u"
    case undoneAt = "ua"
  }

  init(id: UUID, update: BatchOperationItemUpdate) {
    self.id = id
    self.status = update.status
    self.failureCategory = update.failureCategory
    self.replaceFailureCategory = update.replaceFailureCategory ? nil : false
    self.resolvedTorrentID = update.resolvedTorrentID.flatMap {
      BatchOperationSanitizer.isAllowlistedTorrentID($0) ? $0 : nil
    }
    self.reconciledAt = update.reconciledAt
    self.isUndone = update.isUndone
    self.undoneAt = update.undoneAt
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try container.decode(UUID.self, forKey: .id)
    self.status = try container.decode(BatchOutcomeStatus.self, forKey: .status)
    self.failureCategory = try container.decodeIfPresent(
      BatchFailureCategory.self,
      forKey: .failureCategory
    )
    self.replaceFailureCategory = try container.decodeIfPresent(
      Bool.self,
      forKey: .replaceFailureCategory
    )
    if let tid = try container.decodeIfPresent(TorrentID.self, forKey: .resolvedTorrentID) {
      guard BatchOperationSanitizer.isAllowlistedTorrentID(tid) else {
        throw DecodingError.dataCorruptedError(
          forKey: .resolvedTorrentID,
          in: container,
          debugDescription: "Resolved torrent identifier is not allowlisted."
        )
      }
      self.resolvedTorrentID = tid
    } else {
      self.resolvedTorrentID = nil
    }
    self.reconciledAt = try container.decodeIfPresent(Date.self, forKey: .reconciledAt)
    self.isUndone = try container.decodeIfPresent(Bool.self, forKey: .isUndone)
    self.undoneAt = try container.decodeIfPresent(Date.self, forKey: .undoneAt)
  }

  var asItemUpdate: BatchOperationItemUpdate {
    BatchOperationItemUpdate(
      status: status,
      failureCategory: failureCategory,
      replaceFailureCategory: replaceFailureCategory ?? true,
      resolvedTorrentID: resolvedTorrentID,
      reconciledAt: reconciledAt,
      isUndone: isUndone,
      undoneAt: undoneAt
    )
  }
}

private struct BatchOperationDeltaEntry: Codable, Sendable {
  static let currentVersion = 1

  let version: Int
  let sequence: UInt64
  let kind: BatchOperationDeltaKind
  let now: Date
  let recordID: UUID?
  let record: BatchOperationRecord?
  let updates: [BatchOperationDeltaItemUpdate]?
  let retention: BatchHistoryRetentionPolicy?
  let cutoff: Date?
  let removedRecordIDs: [UUID]?

  private enum CodingKeys: String, CodingKey {
    case version = "v"
    case sequence = "q"
    case kind = "k"
    case now = "n"
    case recordID = "r"
    case record = "rec"
    case updates = "u"
    case retention = "pol"
    case cutoff = "cut"
    case removedRecordIDs = "rem"
  }

  init(
    version: Int = BatchOperationDeltaEntry.currentVersion,
    sequence: UInt64,
    kind: BatchOperationDeltaKind,
    now: Date,
    recordID: UUID? = nil,
    record: BatchOperationRecord? = nil,
    updates: [BatchOperationDeltaItemUpdate]? = nil,
    retention: BatchHistoryRetentionPolicy? = nil,
    cutoff: Date? = nil,
    removedRecordIDs: [UUID]? = nil
  ) {
    self.version = version
    self.sequence = sequence
    self.kind = kind
    self.now = now
    self.recordID = recordID
    self.record = record
    self.updates = updates
    self.retention = retention
    self.cutoff = cutoff
    self.removedRecordIDs = removedRecordIDs
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let decodedVersion = try container.decode(Int.self, forKey: .version)
    guard decodedVersion >= 1 && decodedVersion <= Self.currentVersion else {
      throw DecodingError.dataCorruptedError(
        forKey: .version,
        in: container,
        debugDescription: "Unsupported batch operation delta version: \(decodedVersion)."
      )
    }
    self.version = decodedVersion
    self.sequence = try container.decode(UInt64.self, forKey: .sequence)
    self.kind = try container.decode(BatchOperationDeltaKind.self, forKey: .kind)
    self.now = try container.decode(Date.self, forKey: .now)
    self.recordID = try container.decodeIfPresent(UUID.self, forKey: .recordID)
    self.record = try container.decodeIfPresent(BatchOperationRecord.self, forKey: .record)
    self.updates = try container.decodeIfPresent(
      [BatchOperationDeltaItemUpdate].self,
      forKey: .updates
    )
    self.retention = try container.decodeIfPresent(
      BatchHistoryRetentionPolicy.self,
      forKey: .retention
    )
    self.cutoff = try container.decodeIfPresent(Date.self, forKey: .cutoff)
    self.removedRecordIDs = try container.decodeIfPresent([UUID].self, forKey: .removedRecordIDs)

    switch kind {
    case .recordIntent, .replaceRecord:
      guard record != nil else {
        throw DecodingError.dataCorruptedError(
          forKey: .record,
          in: container,
          debugDescription: "Missing record payload in delta entry."
        )
      }
    case .updateItemStatuses:
      guard recordID != nil, let updates else {
        throw DecodingError.dataCorruptedError(
          forKey: .updates,
          in: container,
          debugDescription: "Missing recordID or updates payload in delta entry."
        )
      }
      var seenIDs = Set<UUID>()
      seenIDs.reserveCapacity(updates.count)
      for update in updates {
        guard seenIDs.insert(update.id).inserted else {
          throw DecodingError.dataCorruptedError(
            forKey: .updates,
            in: container,
            debugDescription: "Duplicate item ID in delta updates payload."
          )
        }
      }
    case .updateRetentionPolicy:
      guard retention != nil else {
        throw DecodingError.dataCorruptedError(
          forKey: .retention,
          in: container,
          debugDescription: "Missing retention policy in delta entry."
        )
      }
    case .clearOlderThan:
      guard cutoff != nil else {
        throw DecodingError.dataCorruptedError(
          forKey: .cutoff,
          in: container,
          debugDescription: "Missing cutoff date in delta entry."
        )
      }
    case .markRestartPendingAsUnknown, .pruneExpired:
      break
    }
  }

  func apply(
    to archive: inout BatchHistoryArchive,
    indexCache: inout [UUID: [UUID: Int]]
  ) throws {
    switch kind {
    case .recordIntent:
      guard let record else {
        throw BatchOperationLogError.writeFailed("Missing record in intent delta.")
      }
      archive.records.removeAll { $0.id == record.id }
      archive.records.insert(record, at: 0)
      indexCache.removeValue(forKey: record.id)
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
      } else {
        archive.prune(now: now)
      }
    case .updateItemStatuses:
      guard let recordID, let updates else {
        throw BatchOperationLogError.writeFailed("Missing fields in item update delta.")
      }
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == recordID }) else {
        throw BatchOperationLogError.recordNotFound
      }
      let recordCreatedAt = archive.records[recordIndex].createdAt
      let items = archive.records[recordIndex].items
      let indexMap: [UUID: Int]?
      if let cached = indexCache[recordID], cached.count == items.count {
        indexMap = cached
      } else {
        var built: [UUID: Int] = [:]
        built.reserveCapacity(items.count)
        var unique = true
        for index in items.indices {
          if built.updateValue(index, forKey: items[index].id) != nil {
            unique = false
            break
          }
        }
        if unique {
          indexCache[recordID] = built
          indexMap = built
        } else {
          indexMap = nil
        }
      }
      if let indexMap {
        for deltaUpdate in updates {
          if let itemIndex = indexMap[deltaUpdate.id] {
            deltaUpdate.asItemUpdate.apply(
              to: &archive.records[recordIndex].items[itemIndex],
              at: now
            )
          }
        }
      } else {
        let map = Dictionary(
          updates.map { ($0.id, $0.asItemUpdate) },
          uniquingKeysWith: { _, latest in latest }
        )
        for index in archive.records[recordIndex].items.indices {
          let itemID = archive.records[recordIndex].items[index].id
          if let update = map[itemID] {
            update.apply(to: &archive.records[recordIndex].items[index], at: now)
          }
        }
      }
      archive.records[recordIndex].updatedAt = now
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
        indexCache.removeAll()
      } else if BatchOperationLogMutation.needsPruneAfterItemUpdate(
        records: archive.records,
        recordIndex: recordIndex,
        recordCreatedAt: recordCreatedAt,
        retention: archive.retention,
        now: now
      ) {
        archive.prune(now: now)
        indexCache.removeAll()
      }
    case .replaceRecord:
      guard let record else {
        throw BatchOperationLogError.writeFailed("Missing record in replace delta.")
      }
      guard let recordIndex = archive.records.firstIndex(where: { $0.id == record.id }) else {
        throw BatchOperationLogError.recordNotFound
      }
      archive.records[recordIndex] = record
      indexCache.removeValue(forKey: record.id)
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
      } else {
        archive.prune(now: now)
      }
    case .markRestartPendingAsUnknown:
      _ = BatchOperationLogMutation.transitionPendingToUnknown(in: &archive.records, now: now)
    case .updateRetentionPolicy:
      guard let retention else {
        throw BatchOperationLogError.writeFailed("Missing retention policy in delta.")
      }
      archive.retention = retention.clamped
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
      } else {
        archive.prune(now: now)
      }
      indexCache.removeAll()
    case .clearOlderThan:
      if let removedRecordIDs {
        let removedSet = Set(removedRecordIDs)
        archive.records.removeAll { removedSet.contains($0.id) }
      } else {
        guard let cutoff else {
          throw BatchOperationLogError.writeFailed("Missing cutoff in clear delta.")
        }
        archive.records.removeAll { $0.createdAt < cutoff }
      }
      indexCache.removeAll()
    case .pruneExpired:
      if let removedRecordIDs {
        BatchOperationLogMutation.removeAndSort(
          in: &archive.records,
          removedIDs: removedRecordIDs
        )
      } else {
        archive.prune(now: now)
      }
      indexCache.removeAll()
    }
  }
}

private enum BatchOperationLogMutation {
  static func needsPruneAfterItemUpdate(
    records: [BatchOperationRecord],
    recordIndex: Int,
    recordCreatedAt: Date,
    retention: BatchHistoryRetentionPolicy,
    now: Date
  ) -> Bool {
    let policy = retention.clamped
    let cutoff = now.addingTimeInterval(-TimeInterval(policy.maxAgeDays) * 86_400)
    let hasCreatedAtTieWithNeighbor =
      (recordIndex > 0 && records[recordIndex - 1].createdAt == recordCreatedAt)
      || (recordIndex + 1 < records.count && records[recordIndex + 1].createdAt == recordCreatedAt)
    return records.count > policy.maxRecords
      || (records.last.map { $0.createdAt < cutoff } ?? false)
      || hasCreatedAtTieWithNeighbor
  }

  static func removedIDs(before: [UUID], after: [BatchOperationRecord]) -> [UUID] {
    let surviving = Set(after.map(\.id))
    return before.filter { !surviving.contains($0) }
  }

  static func sortNewestFirst(_ records: [BatchOperationRecord]) -> [BatchOperationRecord] {
    records.sorted { lhs, rhs in
      if lhs.createdAt != rhs.createdAt {
        return lhs.createdAt > rhs.createdAt
      }
      return lhs.updatedAt > rhs.updatedAt
    }
  }

  static func removeAndSort(in records: inout [BatchOperationRecord], removedIDs: [UUID]) {
    if !removedIDs.isEmpty {
      let removedSet = Set(removedIDs)
      records.removeAll { removedSet.contains($0.id) }
    }
    records = sortNewestFirst(records)
  }

  static func transitionPendingToUnknown(
    in records: inout [BatchOperationRecord],
    now: Date
  ) -> Int {
    var updatedCount = 0
    for recordIndex in records.indices {
      var record = records[recordIndex]
      var didMutateRecord = false
      for itemIndex in record.items.indices where record.items[itemIndex].status == .requested {
        record.items[itemIndex].status = .unknown
        record.items[itemIndex].failureCategory = .interrupted
        record.items[itemIndex].updatedAt = now
        didMutateRecord = true
        updatedCount += 1
      }
      if didMutateRecord {
        record.updatedAt = now
        records[recordIndex] = record
      }
    }
    return updatedCount
  }
}
