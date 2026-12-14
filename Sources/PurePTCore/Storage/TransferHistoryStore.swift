import Foundation
import OSLog

/// On-disk archive mapping server profile IDs to retained transfer histories.
public struct TransferHistoryArchive: Codable, Equatable, Sendable {
  /// Current JSON archive schema version.
  public static let currentSchemaVersion = 1

  /// Schema version stored in the archive.
  public var schemaVersion: Int
  /// Retained transfer histories keyed by server profile UUID string.
  public var servers: [String: ServerTransferHistory]

  /// Creates a transfer history archive.
  public init(
    schemaVersion: Int = TransferHistoryArchive.currentSchemaVersion,
    servers: [String: ServerTransferHistory] = [:]
  ) {
    self.schemaVersion = schemaVersion
    self.servers = servers
  }

  /// Decodes a transfer history archive with schema and empty-map defaults.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.schemaVersion =
      try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
      ?? Self.currentSchemaVersion
    self.servers =
      try container.decodeIfPresent([String: ServerTransferHistory].self, forKey: .servers) ?? [:]
  }
}

/// Persistence interface for recording and reading per-server transfer histories.
public protocol TransferHistoryStoring: Sendable {
  /// Returns the retained transfer history for the specified server profile.
  func history(for serverID: UUID) -> ServerTransferHistory
  /// Records analytics metrics for a server at `timestamp` and returns updated history.
  @discardableResult
  func record(
    analytics: SeedingAnalyticsSnapshot,
    for serverID: UUID,
    at timestamp: Date
  ) -> ServerTransferHistory
  /// Deletes any retained transfer history for the given server profile.
  func removeHistory(for serverID: UUID)
  /// Flushes pending writes synchronously.
  func flush()
  /// Schedules an asynchronous flush of pending writes.
  func flushAsync()
  /// Suspends until any background initial disk load completes.
  func loadInitialArchiveIfNeeded() async
}

extension TransferHistoryStoring {
  /// Default implementation delegating asynchronous flushes to `flush()`.
  public func flushAsync() {
    flush()
  }

  /// Default no-op implementation when loading is synchronous.
  public func loadInitialArchiveIfNeeded() async {}
}

/// Thread-safe in-memory implementation of `TransferHistoryStoring` for previews and tests.
public final class InMemoryTransferHistoryStore: TransferHistoryStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var archive = TransferHistoryArchive()

  /// Creates an empty in-memory transfer history store.
  public init() {}

  /// Returns retained history for the given server profile.
  public func history(for serverID: UUID) -> ServerTransferHistory {
    lock.withLock {
      archive.servers[serverID.uuidString] ?? .empty
    }
  }

  /// Records analytics metrics for the given server profile in memory.
  @discardableResult
  public func record(
    analytics: SeedingAnalyticsSnapshot,
    for serverID: UUID,
    at timestamp: Date
  ) -> ServerTransferHistory {
    lock.withLock {
      var serverHistory = archive.servers[serverID.uuidString] ?? .empty
      serverHistory.record(analytics: analytics, at: timestamp)
      archive.servers[serverID.uuidString] = serverHistory
      return serverHistory
    }
  }

  /// Removes all in-memory history for the given server profile.
  public func removeHistory(for serverID: UUID) {
    lock.withLock {
      _ = archive.servers.removeValue(forKey: serverID.uuidString)
    }
  }

  /// No-op flush for in-memory storage.
  public func flush() {}
}

/// Atomic file-backed transfer history store with throttled background persistence.
public final class FileTransferHistoryStore: TransferHistoryStoring, @unchecked Sendable {
  /// Default minimum interval in seconds between throttled disk writes.
  public static let defaultMinPersistInterval: TimeInterval = 60

  private static let logger = Logger(
    subsystem: "com.purept.app",
    category: "TransferHistoryStore"
  )

  private let fileURL: URL
  private let minPersistInterval: TimeInterval
  private let stateLock = NSLock()
  private let writeQueue = DispatchQueue(
    label: "com.purept.transfer-history.write",
    qos: .utility
  )

  private var archive: TransferHistoryArchive
  private var lastPersistedAt: Date?
  private var hasPendingChanges = false
  private var hasLoadedFromDisk: Bool
  private var pendingRemovals: Set<String> = []
  private var loadWaiters: [CheckedContinuation<Void, Never>] = []

  /// Creates a file-backed transfer history store at `fileURL`.
  public init(
    fileURL: URL = FileTransferHistoryStore.defaultFileURL(),
    minPersistInterval: TimeInterval = FileTransferHistoryStore.defaultMinPersistInterval,
    loadSynchronously: Bool = true
  ) {
    self.fileURL = fileURL
    self.minPersistInterval = max(0, minPersistInterval)
    if loadSynchronously {
      self.archive = Self.loadArchive(from: fileURL)
      self.hasLoadedFromDisk = true
    } else {
      self.archive = TransferHistoryArchive()
      self.hasLoadedFromDisk = false
      writeQueue.async { [weak self, fileURL] in
        let loaded = Self.loadArchive(from: fileURL)
        self?.finishBackgroundLoad(loaded)
      }
    }
  }

  /// Waits until any asynchronous initial archive load completes.
  public func loadInitialArchiveIfNeeded() async {
    let alreadyLoaded = stateLock.withLock { hasLoadedFromDisk }
    if alreadyLoaded { return }
    await withCheckedContinuation { continuation in
      let resumeImmediately: Bool = stateLock.withLock {
        if hasLoadedFromDisk {
          return true
        }
        loadWaiters.append(continuation)
        return false
      }
      if resumeImmediately {
        continuation.resume()
      }
    }
  }

  private func finishBackgroundLoad(_ loaded: TransferHistoryArchive) {
    let (waiters, snapshotToWrite): ([CheckedContinuation<Void, Never>], TransferHistoryArchive?) =
      stateLock.withLock {
        if !loaded.servers.isEmpty {
          let hadInMemory = !archive.servers.isEmpty
          var mergedServers = loaded.servers
          for (serverKey, inMemoryHistory) in archive.servers {
            if let diskHistory = mergedServers[serverKey] {
              mergedServers[serverKey] = Self.mergeHistories(
                disk: diskHistory,
                inMemory: inMemoryHistory
              )
            } else {
              mergedServers[serverKey] = inMemoryHistory
            }
          }
          archive.servers = mergedServers
          if hadInMemory {
            hasPendingChanges = true
          }
        }
        if !pendingRemovals.isEmpty {
          for removedKey in pendingRemovals {
            if archive.servers.removeValue(forKey: removedKey) != nil {
              hasPendingChanges = true
            }
          }
          pendingRemovals.removeAll()
        }
        hasLoadedFromDisk = true
        let pending = loadWaiters
        loadWaiters.removeAll()
        let writeSnapshot: TransferHistoryArchive?
        if hasPendingChanges {
          hasPendingChanges = false
          lastPersistedAt = Date()
          writeSnapshot = archive
        } else {
          writeSnapshot = nil
        }
        return (pending, writeSnapshot)
      }
    if let snapshotToWrite {
      Self.writeArchive(snapshotToWrite, to: fileURL)
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  private static func mergeHistories(
    disk: ServerTransferHistory,
    inMemory: ServerTransferHistory
  ) -> ServerTransferHistory {
    var hourlyByStart: [Date: TransferHistorySnapshot] = [:]
    hourlyByStart.reserveCapacity(disk.hourlySnapshots.count + inMemory.hourlySnapshots.count)
    for snap in disk.hourlySnapshots {
      hourlyByStart[snap.bucketStart] = snap
    }
    for snap in inMemory.hourlySnapshots {
      if let existing = hourlyByStart[snap.bucketStart], existing.recordedAt > snap.recordedAt {
        continue
      }
      hourlyByStart[snap.bucketStart] = snap
    }

    var dailyByStart: [Date: TransferHistorySnapshot] = [:]
    dailyByStart.reserveCapacity(disk.dailySnapshots.count + inMemory.dailySnapshots.count)
    for snap in disk.dailySnapshots {
      dailyByStart[snap.bucketStart] = snap
    }
    for snap in inMemory.dailySnapshots {
      if let existing = dailyByStart[snap.bucketStart], existing.recordedAt > snap.recordedAt {
        continue
      }
      dailyByStart[snap.bucketStart] = snap
    }

    return ServerTransferHistory(
      hourlySnapshots: Array(hourlyByStart.values),
      dailySnapshots: Array(dailyByStart.values)
    )
  }

  /// Returns the default Application Support URL for storing transfer history.
  public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("transfer-history-v1.json", isDirectory: false)
  }

  /// Returns retained transfer history for the specified server profile.
  public func history(for serverID: UUID) -> ServerTransferHistory {
    stateLock.withLock {
      archive.servers[serverID.uuidString] ?? .empty
    }
  }

  /// Records analytics metrics for a server and schedules throttled disk persistence.
  @discardableResult
  public func record(
    analytics: SeedingAnalyticsSnapshot,
    for serverID: UUID,
    at timestamp: Date
  ) -> ServerTransferHistory {
    let serverKey = serverID.uuidString
    let (updatedHistory, snapshotToPersist) = stateLock.withLock {
      pendingRemovals.remove(serverKey)
      var serverHistory = archive.servers[serverKey] ?? .empty
      let result = serverHistory.recordChange(analytics: analytics, at: timestamp)
      guard result.didChange else {
        return (serverHistory, nil as TransferHistoryArchive?)
      }
      archive.servers[serverKey] = serverHistory
      hasPendingChanges = true

      guard hasLoadedFromDisk else {
        return (serverHistory, nil as TransferHistoryArchive?)
      }

      let intervalElapsed: Bool
      if let lastPersistedAt {
        intervalElapsed = abs(timestamp.timeIntervalSince(lastPersistedAt)) >= minPersistInterval
      } else {
        intervalElapsed = true
      }
      let shouldPersist = result.insertedBucket || intervalElapsed
      guard shouldPersist else {
        return (serverHistory, nil as TransferHistoryArchive?)
      }
      hasPendingChanges = false
      lastPersistedAt = timestamp
      return (serverHistory, archive)
    }

    if let snapshotToPersist {
      writeQueue.async { [fileURL] in
        Self.writeArchive(snapshotToPersist, to: fileURL)
      }
    }

    return updatedHistory
  }

  /// Removes retained transfer history for the specified server profile.
  public func removeHistory(for serverID: UUID) {
    let serverKey = serverID.uuidString
    let removedSnapshot: TransferHistoryArchive? = stateLock.withLock {
      let removed = archive.servers.removeValue(forKey: serverKey) != nil
      guard hasLoadedFromDisk else {
        pendingRemovals.insert(serverKey)
        if removed {
          hasPendingChanges = true
        }
        return nil
      }
      guard removed else {
        return nil
      }
      hasPendingChanges = false
      lastPersistedAt = Date()
      return archive
    }
    guard let removedSnapshot else { return }
    writeQueue.async { [fileURL] in
      Self.writeArchive(removedSnapshot, to: fileURL)
    }
  }

  /// Synchronously flushes any dirty archive state to disk.
  public func flush() {
    writeQueue.sync { [fileURL] in
      let snapshotToWrite: TransferHistoryArchive? = stateLock.withLock {
        guard hasPendingChanges else { return nil }
        hasPendingChanges = false
        lastPersistedAt = Date()
        return archive
      }
      if let snapshotToWrite {
        Self.writeArchive(snapshotToWrite, to: fileURL)
      }
    }
  }

  /// Asynchronously flushes any dirty archive state to disk.
  public func flushAsync() {
    writeQueue.async { [weak self, fileURL] in
      guard let self else { return }
      let snapshotToWrite: TransferHistoryArchive? = self.stateLock.withLock {
        guard self.hasPendingChanges else { return nil }
        self.hasPendingChanges = false
        self.lastPersistedAt = Date()
        return self.archive
      }
      if let snapshotToWrite {
        Self.writeArchive(snapshotToWrite, to: fileURL)
      }
    }
  }

  private static func loadArchive(from fileURL: URL) -> TransferHistoryArchive {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: fileURL.path) else {
      return TransferHistoryArchive()
    }
    do {
      let data = try Data(contentsOf: fileURL)
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return try decoder.decode(TransferHistoryArchive.self, from: data)
    } catch {
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      logger.error("Failed to load transfer history archive: \(errorDesc, privacy: .public)")
      backupCorruptArchive(at: fileURL, fileManager: fileManager)
      return TransferHistoryArchive()
    }
  }

  private static func backupCorruptArchive(at fileURL: URL, fileManager: FileManager) {
    let directory = fileURL.deletingLastPathComponent()
    let baseName = fileURL.deletingPathExtension().lastPathComponent
    let ext = fileURL.pathExtension.isEmpty ? "json" : fileURL.pathExtension
    let timestamp = Int(Date().timeIntervalSince1970)
    var backupURL = directory.appendingPathComponent("\(baseName).corrupt-\(timestamp).\(ext)")
    if fileManager.fileExists(atPath: backupURL.path) {
      backupURL = directory.appendingPathComponent(
        "\(baseName).corrupt-\(timestamp)-\(UUID().uuidString).\(ext)"
      )
    }
    do {
      try fileManager.moveItem(at: fileURL, to: backupURL)
    } catch {
      let backupError = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      logger.error("Failed to back up corrupt transfer history: \(backupError, privacy: .public)")
    }
  }

  private static func writeArchive(_ archive: TransferHistoryArchive, to fileURL: URL) {
    do {
      let directory = fileURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(archive)
      try data.write(to: fileURL, options: [.atomic])
    } catch {
      let errorDesc = SensitiveTextRedactor.redactSensitiveText(error.localizedDescription)
      logger.error("Failed to persist transfer history archive: \(errorDesc, privacy: .public)")
    }
  }
}
