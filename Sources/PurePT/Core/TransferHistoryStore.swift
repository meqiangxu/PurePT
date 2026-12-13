import Foundation
import OSLog

struct TransferHistoryArchive: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int
  var servers: [String: ServerTransferHistory]

  init(
    schemaVersion: Int = TransferHistoryArchive.currentSchemaVersion,
    servers: [String: ServerTransferHistory] = [:]
  ) {
    self.schemaVersion = schemaVersion
    self.servers = servers
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.schemaVersion =
      try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
      ?? Self.currentSchemaVersion
    self.servers =
      try container.decodeIfPresent([String: ServerTransferHistory].self, forKey: .servers) ?? [:]
  }
}

protocol TransferHistoryStoring: Sendable {
  func history(for serverID: UUID) -> ServerTransferHistory
  @discardableResult
  func record(
    analytics: SeedingAnalyticsSnapshot,
    for serverID: UUID,
    at timestamp: Date
  ) -> ServerTransferHistory
  func removeHistory(for serverID: UUID)
  func flush()
}

final class InMemoryTransferHistoryStore: TransferHistoryStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var archive = TransferHistoryArchive()

  func history(for serverID: UUID) -> ServerTransferHistory {
    lock.withLock {
      archive.servers[serverID.uuidString] ?? .empty
    }
  }

  @discardableResult
  func record(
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

  func removeHistory(for serverID: UUID) {
    lock.withLock {
      _ = archive.servers.removeValue(forKey: serverID.uuidString)
    }
  }

  func flush() {}
}

final class FileTransferHistoryStore: TransferHistoryStoring, @unchecked Sendable {
  static let defaultMinPersistInterval: TimeInterval = 60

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

  init(
    fileURL: URL = FileTransferHistoryStore.defaultFileURL(),
    minPersistInterval: TimeInterval = FileTransferHistoryStore.defaultMinPersistInterval
  ) {
    self.fileURL = fileURL
    self.minPersistInterval = max(0, minPersistInterval)
    self.archive = Self.loadArchive(from: fileURL)
  }

  static func defaultFileURL(fileManager: FileManager = .default) -> URL {
    let baseURL =
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fileManager.temporaryDirectory
    return
      baseURL
      .appendingPathComponent("PurePT", isDirectory: true)
      .appendingPathComponent("transfer-history-v1.json", isDirectory: false)
  }

  func history(for serverID: UUID) -> ServerTransferHistory {
    stateLock.withLock {
      archive.servers[serverID.uuidString] ?? .empty
    }
  }

  @discardableResult
  func record(
    analytics: SeedingAnalyticsSnapshot,
    for serverID: UUID,
    at timestamp: Date
  ) -> ServerTransferHistory {
    let (updatedHistory, shouldSchedulePersist) = stateLock.withLock {
      var serverHistory = archive.servers[serverID.uuidString] ?? .empty
      let insertedNewBucket = serverHistory.record(analytics: analytics, at: timestamp)
      archive.servers[serverID.uuidString] = serverHistory
      hasPendingChanges = true

      let intervalElapsed: Bool
      if let lastPersistedAt {
        intervalElapsed = abs(timestamp.timeIntervalSince(lastPersistedAt)) >= minPersistInterval
      } else {
        intervalElapsed = true
      }
      let shouldPersist = insertedNewBucket || intervalElapsed
      if shouldPersist {
        lastPersistedAt = timestamp
      }
      return (serverHistory, shouldPersist)
    }

    if shouldSchedulePersist {
      let snapshot = stateLock.withLock {
        hasPendingChanges = false
        return archive
      }
      writeQueue.async { [fileURL] in
        Self.writeArchive(snapshot, to: fileURL)
      }
    }

    return updatedHistory
  }

  func removeHistory(for serverID: UUID) {
    let removedSnapshot: TransferHistoryArchive? = stateLock.withLock {
      guard archive.servers.removeValue(forKey: serverID.uuidString) != nil else {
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

  func flush() {
    let snapshotToWrite: TransferHistoryArchive? = stateLock.withLock {
      guard hasPendingChanges else { return nil }
      hasPendingChanges = false
      lastPersistedAt = Date()
      return archive
    }
    writeQueue.sync { [fileURL] in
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
      return TransferHistoryArchive()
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
