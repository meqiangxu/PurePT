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

/// Atomic file-backed batch operation log store enforcing bounded retention and `0600` permissions.
public final class FileBatchOperationLogStore: BatchOperationLogStoring, @unchecked Sendable {
  private let fileURL: URL
  private let lock = NSLock()
  private var archive: BatchHistoryArchive
  private var unreadableLoadError: String?

  /// Creates a file-backed store rooted at `fileURL`.
  public init(fileURL: URL = FileBatchOperationLogStore.defaultFileURL()) {
    self.fileURL = fileURL
    let loadResult = Self.loadArchive(from: fileURL)
    self.archive = loadResult.archive
    self.unreadableLoadError = loadResult.error
  }

  /// Non-nil when an existing archive file could not be read or decoded safely on startup.
  public var loadError: String? {
    lock.withLock { unreadableLoadError }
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

  /// Returns all retained records ordered newest-first.
  public func loadAll() -> [BatchOperationRecord] {
    lock.withLock { archive.records }
  }

  /// Returns the persisted retention policy.
  public func loadRetentionPolicy() -> BatchHistoryRetentionPolicy {
    lock.withLock { archive.retention }
  }

  /// Updates the retention policy, prunes records, and persists atomically.
  public func updateRetentionPolicy(_ policy: BatchHistoryRetentionPolicy, now: Date) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      candidate.retention = policy.clamped
      candidate.prune(now: now)
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  /// Persists write-ahead intent synchronously before any server request is dispatched.
  public func recordIntent(_ record: BatchOperationRecord, now: Date) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      candidate.records.removeAll { $0.id == record.id }
      candidate.records.insert(record, at: 0)
      candidate.prune(now: now)
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  /// Updates one or more item statuses and persists atomically.
  public func updateItemStatuses(
    recordID: UUID,
    updates: [UUID: BatchOperationItemUpdate],
    now: Date
  ) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      guard let recordIndex = candidate.records.firstIndex(where: { $0.id == recordID }) else {
        throw BatchOperationLogError.recordNotFound
      }
      var record = candidate.records[recordIndex]
      for index in record.items.indices {
        if let update = updates[record.items[index].id] {
          update.apply(to: &record.items[index], at: now)
        }
      }
      record.updatedAt = now
      candidate.records[recordIndex] = record
      candidate.prune(now: now)
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  /// Replaces an existing record and persists atomically.
  public func replaceRecord(_ record: BatchOperationRecord, now: Date) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      guard let recordIndex = candidate.records.firstIndex(where: { $0.id == record.id }) else {
        throw BatchOperationLogError.recordNotFound
      }
      candidate.records[recordIndex] = record
      candidate.prune(now: now)
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  /// Converts any leftover `requested` items from a prior session to `unknown` (`interrupted`).
  @discardableResult
  public func markRestartPendingAsUnknown(now: Date) throws -> Int {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      let updatedCount = BatchOperationLogMutation.transitionPendingToUnknown(
        in: &candidate.records,
        now: now
      )
      guard updatedCount > 0 else { return 0 }
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
      return updatedCount
    }
  }

  /// Clears all retained operation history records, backing up corrupt files first.
  public func clearAll() throws {
    try lock.withLock {
      if unreadableLoadError != nil {
        try Self.backupCorruptArchive(at: fileURL)
      }
      let candidate = BatchHistoryArchive(retention: archive.retention, records: [])
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
      unreadableLoadError = nil
    }
  }

  /// Clears retained records created strictly before `cutoff` and persists atomically.
  public func clear(olderThan cutoff: Date) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      candidate.records.removeAll { $0.createdAt < cutoff }
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  /// Prunes records exceeding retention bounds and persists if anything changed.
  public func pruneExpired(now: Date) throws {
    try lock.withLock {
      try ensureReadableLocked()
      var candidate = archive
      let before = candidate.records.count
      candidate.prune(now: now)
      guard candidate.records.count != before else { return }
      try Self.writeArchive(candidate, to: fileURL)
      archive = candidate
    }
  }

  private func ensureReadableLocked() throws {
    if let unreadableLoadError {
      throw BatchOperationLogError.writeFailed(unreadableLoadError)
    }
  }

  private static func loadArchive(
    from fileURL: URL
  ) -> (archive: BatchHistoryArchive, error: String?) {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: fileURL.path) else {
      return (BatchHistoryArchive(), nil)
    }
    do {
      let data = try Data(contentsOf: fileURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      let decoded = try decoder.decode(BatchHistoryArchive.self, from: data)
      return (decoded, nil)
    } catch {
      let detail = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      return (
        BatchHistoryArchive(),
        "Existing operation history could not be read: \(detail)"
      )
    }
  }

  private static func backupCorruptArchive(at fileURL: URL) throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: fileURL.path) else { return }
    let stamp = Int(Date().timeIntervalSince1970)
    let backupURL = fileURL.deletingLastPathComponent()
      .appendingPathComponent("batch-operation-log-corrupt-\(stamp)-\(UUID().uuidString).json")
    do {
      try fileManager.copyItem(at: fileURL, to: backupURL)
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

  private static func writeArchive(_ archive: BatchHistoryArchive, to fileURL: URL) throws {
    let fileManager = FileManager.default
    let parentURL = fileURL.deletingLastPathComponent()
    let tempURL = parentURL.appendingPathComponent(
      ".batch-operation-log-\(UUID().uuidString).tmp"
    )
    do {
      try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      encoder.dateEncodingStrategy = .iso8601
      let data = try encoder.encode(archive)
      let attributes: [FileAttributeKey: Any]
      #if canImport(Darwin)
        attributes = [.posixPermissions: NSNumber(value: 0o600)]
      #else
        attributes = [:]
      #endif
      guard fileManager.createFile(atPath: tempURL.path, contents: data, attributes: attributes)
      else {
        throw BatchOperationLogError.writeFailed("Unable to create temporary history file.")
      }
      #if canImport(Darwin)
        try fileManager.setAttributes(
          [.posixPermissions: NSNumber(value: 0o600)],
          ofItemAtPath: tempURL.path
        )
      #endif
      #if canImport(Darwin)
        if Darwin.rename(tempURL.path, fileURL.path) != 0 {
          let code = errno
          throw BatchOperationLogError.writeFailed(
            "Unable to atomically replace history file (errno \(code))."
          )
        }
      #else
        if fileManager.fileExists(atPath: fileURL.path) {
          _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
        } else {
          try fileManager.moveItem(at: tempURL, to: fileURL)
        }
      #endif
    } catch let error as BatchOperationLogError {
      try? fileManager.removeItem(at: tempURL)
      throw error
    } catch {
      try? fileManager.removeItem(at: tempURL)
      throw BatchOperationLogError.writeFailed(error.localizedDescription)
    }
  }
}

private enum BatchOperationLogMutation {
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
